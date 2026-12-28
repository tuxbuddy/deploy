// Build this test adapter inside the pinned ebpf-sensor module on the
// disposable runner. It loads no BPF programs and uses only the CRI reader.
package main

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"

	"github.com/tuxbuddy/manage-plugins/ebpf-sensor/internal/cri"
)

func main() {
	if len(os.Args) != 2 {
		os.Exit(2)
	}
	n, err := strconv.ParseUint(os.Args[1], 10, 32)
	if err != nil || n == 0 {
		os.Exit(2)
	}
	pid := uint32(n)
	socket := cri.DetectSocket(os.Stat)
	if socket == "" {
		os.Exit(3)
	}
	client, closeClient, err := cri.Dial(socket, 3*time.Second)
	if err != nil {
		os.Exit(4)
	}
	defer closeClient()
	// Check the disabled path against the very same live test process.
	if _, ok, err := cri.New("", nil, 0, 0, 0).Lookup(pid); ok || err != nil {
		os.Exit(5)
	}
	info, ok, err := cri.New(socket, client, 0, 0, 0).Lookup(pid)
	if err != nil || !ok || info.Namespace != "phase-b" || info.ContainerName != "app" || info.PodUID == "" {
		os.Exit(6)
	}
	line, err := os.ReadFile(fmt.Sprintf("/proc/%d/cgroup", pid))
	if err != nil || !strings.HasPrefix(string(line), "0::/") {
		os.Exit(7)
	}
	ref, valid := cri.ParseCgroupRef(strings.TrimSpace(string(line)))
	if !valid || ref.ID != info.ContainerID || ref.PodUID != info.PodUID {
		os.Exit(8)
	}
	dir := filepath.Join("/sys/fs/cgroup", strings.TrimSpace(string(line)[3:]))
	data, err := os.ReadFile(filepath.Join(dir, "cpu.stat"))
	if err != nil {
		os.Exit(9)
	}
	result := info.Labels()
	result["disabled_resolved"] = false
	result["at_ns"] = time.Now().UnixNano()
	for _, row := range strings.Split(string(data), "\n") {
		fields := strings.Fields(row)
		if len(fields) == 2 && (fields[0] == "nr_throttled" || fields[0] == "usage_usec" || fields[0] == "throttled_usec") {
			count, err := strconv.ParseUint(fields[1], 10, 64)
			if err != nil {
				os.Exit(10)
			}
			result[fields[0]] = count
		}
	}
	if err := json.NewEncoder(os.Stdout).Encode(result); err != nil {
		os.Exit(11)
	}
}
