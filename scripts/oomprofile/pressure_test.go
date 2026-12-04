package oomprofile

import (
	"os"
	"runtime"
	"testing"
)

var keep [][]byte

// The profile the core writes under memory pressure, with allocations sampled
// and partly freed as in a running tunnel.
func TestHeapProfileUnderPressure(t *testing.T) {
	runtime.MemProfileRate = 1024
	for round := 0; round < 20; round++ {
		for i := 0; i < 5000; i++ {
			keep = append(keep, make([]byte, 64+i%4096))
		}
		keep = keep[len(keep)/2:]
		runtime.GC()
		for _, name := range []string{"allocs", "heap", "goroutine", "threadcreate"} {
			file := t.TempDir() + "/" + name
			if err := WriteFile(file, name); err != nil {
				t.Fatal(name, err)
			}
			info, err := os.Stat(file)
			if err != nil || info.Size() == 0 {
				t.Fatal(name, "empty")
			}
		}
	}
}
