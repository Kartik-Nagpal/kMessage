package main

import (
	"os"
	"path/filepath"
	"testing"
)

// The Dart side of the boundary is generated. If someone changes core/api
// and forgets to regenerate, the app would be built against the old shape;
// this test is what stops that.
func TestGeneratedFileIsCurrent(t *testing.T) {
	want, err := Generate(filepath.Join("..", "..", "api"))
	if err != nil {
		t.Fatal(err)
	}
	got, err := os.ReadFile(filepath.Join("..", "..", Output))
	if err != nil {
		t.Fatalf("%v\nrun: cd core && go run ./cmd/gendart", err)
	}
	if string(got) != want {
		t.Fatalf("%s is stale: run  cd core && go run ./cmd/gendart", Output)
	}
}

func TestCamel(t *testing.T) {
	for in, want := range map[string]string{"phone_offline": "phoneOffline", "sms": "sms", "in_use": "inUse", "catching_up": "catchingUp"} {
		if got := camel(in); got != want {
			t.Errorf("camel(%q) = %q, want %q", in, got, want)
		}
	}
}
