package shell

import (
	"strings"
	"testing"
)

func TestAllScreensParse(t *testing.T) {
	for _, want := range Screens() {
		got, err := ParseScreen(string(want))
		if err != nil {
			t.Fatalf("ParseScreen(%q): %v", want, err)
		}
		if got != want {
			t.Fatalf("ParseScreen(%q) = %q", want, got)
		}
	}
	if _, err := ParseScreen("settings"); err == nil {
		t.Fatal("ParseScreen accepted an unknown screen")
	}
}

func TestModesParse(t *testing.T) {
	for _, want := range []Mode{ModeOnline, ModeOffline} {
		got, err := ParseMode(string(want))
		if err != nil {
			t.Fatalf("ParseMode(%q): %v", want, err)
		}
		if got != want {
			t.Fatalf("ParseMode(%q) = %q", want, got)
		}
	}
	if _, err := ParseMode("lan"); err == nil {
		t.Fatal("ParseMode accepted an unknown mode")
	}
}

func TestAccountToCharacterNavigation(t *testing.T) {
	state := New()
	if state.Screen() != ScreenAccount {
		t.Fatalf("initial screen = %q, want account", state.Screen())
	}
	if err := state.Apply(ActionContinue); err != nil {
		t.Fatalf("continue: %v", err)
	}
	if state.Screen() != ScreenCharacter {
		t.Fatalf("after continue = %q, want character", state.Screen())
	}
	if err := state.Apply(ActionBack); err != nil {
		t.Fatalf("back: %v", err)
	}
	if state.Screen() != ScreenAccount {
		t.Fatalf("after back = %q, want account", state.Screen())
	}
}

func TestOnlineAndOfflineSelection(t *testing.T) {
	for _, tc := range []struct {
		action Action
		screen Screen
		mode   Mode
	}{
		{ActionOnline, ScreenOnline, ModeOnline},
		{ActionOffline, ScreenOffline, ModeOffline},
	} {
		state := New()
		if err := state.Apply(ActionContinue); err != nil {
			t.Fatalf("continue: %v", err)
		}
		if err := state.Apply(tc.action); err != nil {
			t.Fatalf("%s: %v", tc.action, err)
		}
		if state.Screen() != tc.screen {
			t.Fatalf("%s screen = %q, want %q", tc.action, state.Screen(), tc.screen)
		}
		if err := state.Apply(ActionStart); err != nil {
			t.Fatalf("start: %v", err)
		}
		if !state.Started() || state.Mode() != tc.mode {
			t.Fatalf("%s start = started:%v mode:%q", tc.action, state.Started(), state.Mode())
		}
	}
}

func TestDiagnosticsReturnsToCaller(t *testing.T) {
	for _, startingPoint := range []struct {
		name  string
		setup func(*State) error
		want  Screen
	}{
		{
			name:  "account",
			setup: func(*State) error { return nil },
			want:  ScreenAccount,
		},
		{
			name:  "character",
			setup: func(state *State) error { return state.Apply(ActionContinue) },
			want:  ScreenCharacter,
		},
		{
			name: "online",
			setup: func(state *State) error {
				if err := state.Apply(ActionContinue); err != nil {
					return err
				}
				return state.Apply(ActionOnline)
			},
			want: ScreenOnline,
		},
		{
			name: "offline",
			setup: func(state *State) error {
				if err := state.Apply(ActionContinue); err != nil {
					return err
				}
				return state.Apply(ActionOffline)
			},
			want: ScreenOffline,
		},
	} {
		t.Run(startingPoint.name, func(t *testing.T) {
			state := New()
			if err := startingPoint.setup(state); err != nil {
				t.Fatalf("setup: %v", err)
			}
			if err := state.Apply(ActionDiagnostics); err != nil {
				t.Fatalf("diagnostics: %v", err)
			}
			if state.Screen() != ScreenDiagnostics {
				t.Fatalf("screen = %q, want diagnostics", state.Screen())
			}
			if err := state.Apply(ActionBack); err != nil {
				t.Fatalf("back: %v", err)
			}
			if state.Screen() != startingPoint.want {
				t.Fatalf("returned to %q, want %q", state.Screen(), startingPoint.want)
			}
		})
	}
}

func TestDiagnosticsFromDirectEntryReturnsToAccount(t *testing.T) {
	state, err := NewAt(ScreenDiagnostics)
	if err != nil {
		t.Fatalf("NewAt: %v", err)
	}
	if err := state.Apply(ActionBack); err != nil {
		t.Fatalf("back: %v", err)
	}
	if state.Screen() != ScreenAccount {
		t.Fatalf("screen = %q, want account", state.Screen())
	}
}

func TestInvalidTransitionsAreRejected(t *testing.T) {
	cases := []struct {
		screen Screen
		action Action
	}{
		{ScreenAccount, ActionStart},
		{ScreenAccount, ActionOnline},
		{ScreenCharacter, ActionContinue},
		{ScreenOnline, ActionOffline},
		{ScreenOffline, ActionOnline},
		{ScreenDiagnostics, ActionOnline},
	}
	for _, tc := range cases {
		state, err := NewAt(tc.screen)
		if err != nil {
			t.Fatalf("NewAt(%q): %v", tc.screen, err)
		}
		if err := state.Apply(tc.action); err == nil {
			t.Fatalf("%s accepted on %s", tc.action, tc.screen)
		}
		if state.Screen() != tc.screen {
			t.Fatalf("failed transition changed screen to %q", state.Screen())
		}
	}
}

func TestActionsMatchTransitions(t *testing.T) {
	for _, screen := range Screens() {
		state, err := NewAt(screen)
		if err != nil {
			t.Fatalf("NewAt(%q): %v", screen, err)
		}
		actions := state.Actions()
		if len(actions) == 0 {
			t.Fatalf("%s has no actions", screen)
		}
		for _, action := range actions {
			probe, _ := NewAt(screen)
			if err := probe.Apply(action); err != nil {
				t.Fatalf("%s action %s is advertised but rejected: %v", screen, action, err)
			}
		}
		if text := ActionsText(actions); strings.TrimSpace(text) == "" {
			t.Fatalf("%s action text is empty", screen)
		}
	}
}
