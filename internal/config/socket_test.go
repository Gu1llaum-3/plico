package config

import (
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
)

func TestResolveSocket(t *testing.T) {
	t.Setenv("PLICO_SOCKET_TEST", "/run/custom/plico.sock")
	tests := []struct {
		name    string
		config  string
		want    string
		wantErr string
	}{
		{
			name: "legacy base dir",
			config: `base_dir = "/opt/docker"
[[stack]]
name = "ignored"
repo = "https://example.com/repo.git"`,
			want: defaultSocket(runtime.GOOS, "/opt/docker"),
		},
		{
			name: "explicit socket ignores unrelated secrets and invalid daemon fields",
			config: `base_dir = "${UNSET_BASE_DIR}"
timezone = "Not/AZone"
[api]
socket = "/run/plico/plico.sock"
[git.auths."example.com"]
password = "${UNSET_GIT_TOKEN}"`,
			want: "/run/plico/plico.sock",
		},
		{
			name: "selected socket is interpolated",
			config: `[api]
socket = "${PLICO_SOCKET_TEST}"`,
			want: "/run/custom/plico.sock",
		},
		{
			name: "hash in decoded path is not a comment",
			config: `[api]
socket = "/run/plico/with#hash.sock"`,
			want: "/run/plico/with#hash.sock",
		},
		{
			name: "missing selected variable",
			config: `[api]
socket = "${UNSET_SELECTED_SOCKET}"`,
			wantErr: "UNSET_SELECTED_SOCKET",
		},
		{
			name:    "missing locator",
			config:  `timezone = "Europe/Paris"`,
			wantErr: "set [api].socket or base_dir",
		},
		{
			name: "relative socket",
			config: `[api]
socket = "plico.sock"`,
			wantErr: "absolute path",
		},
		{
			name:    "malformed TOML",
			config:  `[api`,
			wantErr: "expected '.' or ']'",
		},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			path := filepath.Join(t.TempDir(), "config.toml")
			if err := os.WriteFile(path, []byte(tt.config), 0o600); err != nil {
				t.Fatal(err)
			}
			got, err := ResolveSocket(path)
			if tt.wantErr != "" {
				if err == nil || !strings.Contains(err.Error(), tt.wantErr) {
					t.Fatalf("ResolveSocket() error = %v, want containing %q", err, tt.wantErr)
				}
				return
			}
			if err != nil {
				t.Fatal(err)
			}
			if got != tt.want {
				t.Errorf("ResolveSocket() = %q, want %q", got, tt.want)
			}
		})
	}
}

// The default socket is the volatile runtime directory on Linux (where the
// installer and the systemd unit put it), and base_dir elsewhere, for dev
// hosts. The daemon and the CLI must agree, so both use defaultSocket.
func TestDefaultSocket(t *testing.T) {
	t.Parallel()
	tests := []struct {
		goos, baseDir, want string
	}{
		{"linux", "/opt/docker", "/run/plico/plico.sock"},
		{"linux", "", "/run/plico/plico.sock"},
		{"darwin", "/opt/docker", "/opt/docker/plico.sock"},
	}
	for _, tt := range tests {
		if got := defaultSocket(tt.goos, tt.baseDir); got != tt.want {
			t.Errorf("defaultSocket(%s, %q) = %q, want %q", tt.goos, tt.baseDir, got, tt.want)
		}
	}
}

// A config that names only base_dir must locate the same socket the daemon
// would default to, so `plico status` reaches it.
func TestResolveSocketDefaultMatchesDaemon(t *testing.T) {
	t.Parallel()
	path := writeConfig(t, `base_dir = "/opt/docker"
[[stack]]
name = "x"
repo = "https://example.com/r.git"`)
	got, err := ResolveSocket(path)
	if err != nil {
		t.Fatal(err)
	}
	if want := defaultSocket(runtime.GOOS, "/opt/docker"); got != want {
		t.Errorf("ResolveSocket = %q, daemon default = %q", got, want)
	}
}

// On Linux the default does not depend on base_dir, so a client whose
// environment lacks the variables base_dir uses must still find the daemon.
// Elsewhere the socket lives under base_dir and the variable is required.
func TestResolveSocketDefaultIgnoresUnusedBaseDir(t *testing.T) {
	t.Parallel()
	path := writeConfig(t, `base_dir = "${UNSET_BASE_DIR}"`)

	got, err := resolveSocket("linux", path)
	if err != nil {
		t.Fatalf("linux: %v", err)
	}
	if want := "/run/plico/plico.sock"; got != want {
		t.Errorf("linux: got %q, want %q", got, want)
	}

	if _, err := resolveSocket("darwin", path); err == nil || !strings.Contains(err.Error(), "UNSET_BASE_DIR") {
		t.Errorf("darwin: error = %v, want containing UNSET_BASE_DIR", err)
	}
}
