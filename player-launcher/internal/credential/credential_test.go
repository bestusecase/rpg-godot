package credential

import (
	"errors"
	"fmt"
	"strings"
	"testing"
)

func TestEncodeDecodeRoundTrip(t *testing.T) {
	want := Credential{
		Email:    "player@example.com",
		AuthURL:  "https://auth.example.com",
		Password: "correct horse battery staple",
	}
	raw, err := encode(want)
	if err != nil {
		t.Fatalf("encode() error = %v", err)
	}
	got, err := decode(raw)
	if err != nil {
		t.Fatalf("decode() error = %v", err)
	}
	if got != want {
		t.Fatalf("decode() = %+v, want %+v", got, want)
	}
}

func TestEncodeRejectsIncompleteCredentials(t *testing.T) {
	cases := []Credential{
		{},
		{Email: "player@example.com", AuthURL: "https://auth.example.com"},
		{Email: "player@example.com", Password: "secret"},
		{AuthURL: "https://auth.example.com", Password: "secret"},
	}
	for _, value := range cases {
		if _, err := encode(value); !errors.Is(err, ErrInvalidRecord) {
			t.Errorf("encode(%+v) error = %v, want ErrInvalidRecord", value, err)
		}
	}
}

func TestDecodeRejectsMalformedOrStaleRecords(t *testing.T) {
	cases := [][]byte{
		nil,
		[]byte("not json"),
		[]byte(`{"version":1,"email":"player@example.com","auth_url":"https://auth.example.com"}`),
		[]byte(`{"version":2,"email":"player@example.com","auth_url":"https://auth.example.com","password":"secret"}`),
		[]byte(`{"version":1,"email":"","auth_url":"https://auth.example.com","password":"secret"}`),
	}
	for _, raw := range cases {
		got, err := decode(raw)
		if !errors.Is(err, ErrInvalidRecord) {
			t.Errorf("decode(%q) error = %v, want ErrInvalidRecord", raw, err)
		}
		if got != (Credential{}) {
			t.Errorf("decode(%q) = %+v, want the zero credential", raw, got)
		}
	}
}

func TestCredentialFormattingRedactsThePassword(t *testing.T) {
	const password = "correct horse battery staple"
	value := Credential{
		Email:    "player@example.com",
		AuthURL:  "https://auth.example.com",
		Password: password,
	}
	for _, rendered := range []string{
		value.String(),
		value.GoString(),
		fmt.Sprintf("%v", value),
		fmt.Sprintf("%+v", value),
		fmt.Sprintf("%#v", value),
	} {
		if strings.Contains(rendered, password) {
			t.Fatalf("credential formatting leaks the password: %q", rendered)
		}
		if !strings.Contains(rendered, "<redacted>") {
			t.Fatalf("credential formatting does not mark the password redacted: %q", rendered)
		}
	}
}

func TestNewReturnsAStore(t *testing.T) {
	if New() == nil {
		t.Fatal("New() = nil")
	}
}
