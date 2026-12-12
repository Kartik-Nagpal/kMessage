package lock

import (
	"errors"
	"os"
	"os/exec"
	"testing"
)

func TestSecondHolderIsRefusedUntilRelease(t *testing.T) {
	dir := t.TempDir()
	a, err := Acquire(dir)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := Acquire(dir); !errors.Is(err, ErrHeld) {
		t.Fatalf("second Acquire in the same process: got %v, want ErrHeld", err)
	}
	a.Release()
	a.Release() // twice is fine
	b, err := Acquire(dir)
	if err != nil {
		t.Fatalf("after release: %v", err)
	}
	b.Release()
}

// The real case is another process. The test runs itself as that process.
func TestAnotherProcessIsRefused(t *testing.T) {
	if dir := os.Getenv("KM_LOCK_PROBE"); dir != "" {
		l, err := Acquire(dir)
		switch {
		case errors.Is(err, ErrHeld):
			os.Exit(7)
		case err != nil:
			os.Exit(1)
		}
		l.Release()
		os.Exit(0)
	}
	dir := t.TempDir()
	probe := func() int {
		cmd := exec.Command(os.Args[0], "-test.run", "^TestAnotherProcessIsRefused$")
		cmd.Env = append(os.Environ(), "KM_LOCK_PROBE="+dir)
		err := cmd.Run()
		var ee *exec.ExitError
		if errors.As(err, &ee) {
			return ee.ExitCode()
		}
		if err != nil {
			t.Fatal(err)
		}
		return 0
	}
	l, err := Acquire(dir)
	if err != nil {
		t.Fatal(err)
	}
	if code := probe(); code != 7 {
		t.Fatalf("other process while held: exit %d, want 7 (held)", code)
	}
	l.Release()
	if code := probe(); code != 0 {
		t.Fatalf("other process after release: exit %d, want 0", code)
	}
}
