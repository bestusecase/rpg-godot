// Package shell holds the launcher's GUI-independent screen and navigation
// model. A native toolkit can render State later without changing transitions.
package shell

import (
	"fmt"
	"strings"
)

// Screen identifies a top-level launcher destination.
type Screen string

const (
	ScreenAccount     Screen = "account"
	ScreenCharacter   Screen = "character"
	ScreenOnline      Screen = "online"
	ScreenOffline     Screen = "offline"
	ScreenDiagnostics Screen = "diagnostics"
)

// Mode is the chosen play mode. It is empty until the player starts a session.
type Mode string

const (
	ModeNone    Mode = ""
	ModeOnline  Mode = "online"
	ModeOffline Mode = "offline"
)

// Action is an input a future GUI can dispatch to the state machine.
type Action string

const (
	ActionContinue    Action = "continue"
	ActionOnline      Action = "online"
	ActionOffline     Action = "offline"
	ActionStart       Action = "start"
	ActionDiagnostics Action = "diagnostics"
	ActionBack        Action = "back"
)

var allScreens = []Screen{
	ScreenAccount,
	ScreenCharacter,
	ScreenOnline,
	ScreenOffline,
	ScreenDiagnostics,
}

// Screens returns the complete screen catalogue in navigation order.
func Screens() []Screen {
	out := make([]Screen, len(allScreens))
	copy(out, allScreens)
	return out
}

// ParseScreen validates a screen name from the CLI.
func ParseScreen(value string) (Screen, error) {
	for _, screen := range allScreens {
		if string(screen) == value {
			return screen, nil
		}
	}
	return "", fmt.Errorf("unknown screen %q (want account, character, online, offline, or diagnostics)", value)
}

// ParseMode validates a play mode from the CLI.
func ParseMode(value string) (Mode, error) {
	switch Mode(value) {
	case ModeOnline:
		return ModeOnline, nil
	case ModeOffline:
		return ModeOffline, nil
	default:
		return ModeNone, fmt.Errorf("unknown mode %q (want online or offline)", value)
	}
}

// State is the navigation state shared by the CLI shell and a future GUI.
// It is not safe for concurrent use.
type State struct {
	screen  Screen
	mode    Mode
	started bool
	history []Screen
}

// New returns the launcher at its initial account screen.
func New() *State {
	return &State{screen: ScreenAccount}
}

// NewAt returns a state positioned at an arbitrary screen. This is useful for
// diagnostics and for tests that exercise a screen without walking the whole
// navigation tree.
func NewAt(screen Screen) (*State, error) {
	if _, err := ParseScreen(string(screen)); err != nil {
		return nil, err
	}
	return &State{screen: screen}, nil
}

// Screen returns the active screen.
func (s *State) Screen() Screen { return s.screen }

// Mode returns the play mode selected by a successful Start action.
func (s *State) Mode() Mode { return s.mode }

// Started reports whether Start was applied on the online or offline screen.
func (s *State) Started() bool { return s.started }

// Actions lists the transitions available from the active screen.
func (s *State) Actions() []Action {
	switch s.screen {
	case ScreenAccount:
		return []Action{ActionContinue, ActionDiagnostics}
	case ScreenCharacter:
		return []Action{ActionOnline, ActionOffline, ActionBack, ActionDiagnostics}
	case ScreenOnline, ScreenOffline:
		return []Action{ActionStart, ActionBack, ActionDiagnostics}
	case ScreenDiagnostics:
		return []Action{ActionBack}
	default:
		return nil
	}
}

// Apply transitions the state machine. Invalid actions return an error and
// leave the state unchanged.
func (s *State) Apply(action Action) error {
	switch s.screen {
	case ScreenAccount:
		switch action {
		case ActionContinue:
			s.screen = ScreenCharacter
			return nil
		case ActionDiagnostics:
			s.openDiagnostics()
			return nil
		}
	case ScreenCharacter:
		switch action {
		case ActionOnline:
			s.screen = ScreenOnline
			return nil
		case ActionOffline:
			s.screen = ScreenOffline
			return nil
		case ActionBack:
			s.screen = ScreenAccount
			return nil
		case ActionDiagnostics:
			s.openDiagnostics()
			return nil
		}
	case ScreenOnline:
		switch action {
		case ActionStart:
			s.mode = ModeOnline
			s.started = true
			return nil
		case ActionBack:
			s.screen = ScreenCharacter
			return nil
		case ActionDiagnostics:
			s.openDiagnostics()
			return nil
		}
	case ScreenOffline:
		switch action {
		case ActionStart:
			s.mode = ModeOffline
			s.started = true
			return nil
		case ActionBack:
			s.screen = ScreenCharacter
			return nil
		case ActionDiagnostics:
			s.openDiagnostics()
			return nil
		}
	case ScreenDiagnostics:
		if action == ActionBack {
			s.closeDiagnostics()
			return nil
		}
	}
	return fmt.Errorf("action %q is not available on the %s screen", action, s.screen)
}

func (s *State) openDiagnostics() {
	s.history = append(s.history, s.screen)
	s.screen = ScreenDiagnostics
}

func (s *State) closeDiagnostics() {
	if len(s.history) == 0 {
		s.screen = ScreenAccount
		return
	}
	s.screen = s.history[len(s.history)-1]
	s.history = s.history[:len(s.history)-1]
}

// ActionsText formats an action list for the CLI.
func ActionsText(actions []Action) string {
	values := make([]string, len(actions))
	for i, action := range actions {
		values[i] = string(action)
	}
	return strings.Join(values, ", ")
}
