// The isolated container idles until the operator requests one bounded pulse.
package main

import (
	"os"
	"time"
)

func main() {
	if len(os.Args) == 2 && os.Args[1] == "pulse" {
		end := time.Now().Add(4 * time.Second)
		for time.Now().Before(end) {
		}
		return
	}
	time.Sleep(30 * time.Minute)
}
