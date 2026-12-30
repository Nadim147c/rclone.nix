package main

import "testing"

func TestAllowedUID(t *testing.T) {
	for _, tc := range []struct {
		peer, self int
		want       bool
	}{
		{0, 1000, true},
		{1000, 1000, true},
		{1001, 1000, false},
		{1000, 0, false},
	} {
		if got := allowedUID(tc.peer, tc.self); got != tc.want {
			t.Errorf("allowedUID(%d, %d) = %v, want %v", tc.peer, tc.self, got, tc.want)
		}
	}
}
