// Test adapter for the v0.6.0 container collector. Only copies the current
// process's own cgroup files. No host cgroup mount or Docker socket.
package container

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
	"time"
)

func TestDutyLiveQuota(t *testing.T) {
	const root = "/sys/fs/cgroup/"
	read := func(name string) []byte {
		b, e := os.ReadFile(name)
		if e != nil {
			t.Fatal(e)
		}
		return b
	}
	cid := strings.TrimSpace(string(read("/lab/id")))
	if len(cid) != 64 || strings.Trim(cid, "0123456789abcdef") != "" {
		t.Fatal("test ID required")
	}
	base := t.TempDir()
	dir := filepath.Join(base, "docker", cid)
	if err := os.MkdirAll(dir, 0700); err != nil {
		t.Fatal(err)
	}
	writeFile(t, filepath.Join(base, "cgroup.controllers"), string(read(root+"cgroup.controllers")))
	mon := newTask(Options{BaseDir: base, ProcRoot: t.TempDir()}, 4)
	file, err := os.OpenFile("/lab/observed.jsonl", os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0644)
	if err != nil {
		t.Fatal(err)
	}
	defer file.Close()
	enc := json.NewEncoder(file)
	go func() {
		// Fixed duty cycle under both quotas. The only intervention is the cgroup limit.
		for {
			end := time.Now().Add(43 * time.Millisecond)
			for time.Now().Before(end) {
			}
			time.Sleep(57 * time.Millisecond)
		}
	}()
	var prevIdle, prevTotal, priorPeriods, priorThrottle uint64
	started := time.Now()
	for ; time.Since(started) < 10*time.Minute; time.Sleep(4 * time.Second) {
		ts := time.Now()
		for _, f := range []string{"cpu.stat", "cpu.max", "memory.current", "memory.max"} {
			writeFile(t, filepath.Join(dir, f), string(read(root+f)))
		}
		words := strings.Fields(strings.SplitN(string(read("/proc/stat")), "\n", 2)[0])
		if len(words) < 9 || words[0] != "cpu" {
			t.Fatal("missing Linux CPU times")
		}
		var idle, total uint64
		for i, field := range words[1:9] {
			val, err := strconv.ParseUint(field, 10, 64)
			if err != nil {
				t.Fatal(err)
			}
			total += val
			if i == 3 || i == 4 {
				idle += val
			}
		}
		fields := strings.Fields(string(read(filepath.Join(dir, "cpu.stat"))))
		stat := map[string]uint64{}
		for i := 0; i+1 < len(fields); i += 2 {
			stat[fields[i]], _ = strconv.ParseUint(fields[i+1], 10, 64)
		}
		periods, thr := stat["nr_periods"], stat["nr_throttled"]
		list, err := mon.DoCollect(ts)
		if err != nil {
			t.Fatal(err)
		}
		if prevTotal != 0 && total > prevTotal && periods > priorPeriods {
			row := map[string]any{"ts": ts.Unix(), "quota": strings.TrimSpace(string(read(filepath.Join(dir, "cpu.max")))),
				"delta_periods": periods - priorPeriods, "delta_throttled": thr - priorThrottle, "cpu_usage": 100 * (1 - float64(idle-prevIdle)/float64(total-prevTotal))}
			for _, key := range []string{MetricCPUUsage, MetricCPUThrottled} {
				mm := byName(list, key)
				if len(mm) != 1 || mm[0].Tags["container_id"] != cid {
					t.Fatalf("%s missing or wrong ID; %v", key, nameSet(list))
				}
				row[key] = metricValue(t, mm[0])
			}
			if err := enc.Encode(row); err != nil {
				t.Fatal(err)
			}
			if err := file.Sync(); err != nil {
				t.Fatal(err)
			}
			fmt.Println("sample", row["ts"], row["quota"], row[MetricCPUThrottled])
		}
		prevIdle, prevTotal, priorPeriods, priorThrottle = idle, total, periods, thr
		if _, err := os.Stat("/lab/stop"); err == nil {
			return
		}
	}
	t.Fatal("probe safety timeout")
}
