package config

import (
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
	"time"
)

func writeConfig(t *testing.T, content string) string {
	t.Helper()
	path := filepath.Join(t.TempDir(), "config.toml")
	if err := os.WriteFile(path, []byte(content), 0o600); err != nil {
		t.Fatal(err)
	}
	return path
}

const validConfig = `
base_dir = "/opt/docker"
timezone = "Europe/Paris"
poll_interval = "30s"

[ntfy]
url = "https://ntfy.sh/plico-test"

[hooks]
timeout = "2m"

[git.auths."bitbucket.org"]
username = "bot"
password = "${PLICO_TEST_TOKEN}"

[[stack]]
name = "webapp"
repo = "https://bitbucket.org/acme/webapp.git"

[[stack]]
name = "db-tools"
repo = "https://bitbucket.org/acme/db.git"
ref = "prod"
compose_file = "compose.yaml"
force_pull = false
sops_files = [".deploy/secrets.enc.env"]
sops_mode = "exec-env"
verify_timeout = "3m"
`

func TestLoadValidConfigWithDefaults(t *testing.T) {
	t.Setenv("PLICO_TEST_TOKEN", "tok123")
	cfg, err := Load(writeConfig(t, validConfig))
	if err != nil {
		t.Fatal(err)
	}
	if cfg.Git.Auths["bitbucket.org"].Password != "tok123" {
		t.Errorf("interpolation failed: %q", cfg.Git.Auths["bitbucket.org"].Password)
	}
	// defaults
	if cfg.RunTimeout.Duration != 30*time.Minute {
		t.Errorf("run_timeout default = %s", cfg.RunTimeout.Duration)
	}
	if cfg.MaxConcurrentDeploys != 2 {
		t.Errorf("max_concurrent_deploys default = %d", cfg.MaxConcurrentDeploys)
	}
	if cfg.Health.Listen != "127.0.0.1:9444" {
		t.Errorf("health.listen default = %q", cfg.Health.Listen)
	}
	if cfg.StateFile != "/opt/docker/state.json" {
		t.Errorf("state_file legacy default = %q", cfg.StateFile)
	}
	if want := defaultSocket(runtime.GOOS, "/opt/docker"); cfg.Api.Socket != want {
		t.Errorf("api.socket default = %q, want %q", cfg.Api.Socket, want)
	}
	web := cfg.Stacks[0]
	// compose_file is no longer defaulted at Load — it resolves in config.Merge
	// (a repo manifest may supply it), so it stays unset here.
	if web.Ref != "main" || web.ComposeFile != "" || !web.ForcePullEnabled() {
		t.Errorf("stack defaults not applied: %+v", web)
	}
	if web.HookTimeout.Duration != 2*time.Minute {
		t.Errorf("stack hook_timeout should inherit [hooks].timeout, got %s", web.HookTimeout.Duration)
	}
	if web.VerifyTimeout.Duration != 90*time.Second {
		t.Errorf("verify_timeout default = %s", web.VerifyTimeout.Duration)
	}
	db := cfg.Stacks[1]
	if db.ForcePullEnabled() {
		t.Error("force_pull=false not honored")
	}
	if db.VerifyTimeout.Duration != 3*time.Minute {
		t.Errorf("explicit verify_timeout lost: %s", db.VerifyTimeout.Duration)
	}
}

func TestStackPathDecodesAndDefaultsEmpty(t *testing.T) {
	t.Parallel()
	cfg, err := Load(writeConfig(t, `
base_dir = "/opt/docker"
[[stack]]
name = "traefik"
repo = "https://example.com/infra.git"
path = "traefik"
[[stack]]
name = "root"
repo = "https://example.com/single.git"
`))
	if err != nil {
		t.Fatal(err)
	}
	if cfg.Stacks[0].Path != "traefik" {
		t.Errorf("path not decoded: %q", cfg.Stacks[0].Path)
	}
	if cfg.Stacks[1].Path != "" {
		t.Errorf("unset path must default to empty (repo root), got %q", cfg.Stacks[1].Path)
	}
}

func TestDriftDefaultsAndPerStackOptOut(t *testing.T) {
	t.Parallel()
	cfg, err := Load(writeConfig(t, `
base_dir = "/opt/docker"
[[stack]]
name = "watched"
repo = "https://example.com/a.git"
[[stack]]
name = "noisy"
repo = "https://example.com/b.git"
drift_check = false
`))
	if err != nil {
		t.Fatal(err)
	}
	if cfg.DriftInterval.Duration != 2*time.Minute {
		t.Errorf("drift_interval default = %s, want 2m", cfg.DriftInterval.Duration)
	}
	if cfg.DriftCheck == nil || !*cfg.DriftCheck {
		t.Errorf("drift_check global default should be true, got %v", cfg.DriftCheck)
	}
	if !cfg.Stacks[0].DriftCheckEnabled() {
		t.Error("stack without drift_check should inherit the global true")
	}
	if cfg.Stacks[1].DriftCheckEnabled() {
		t.Error("stack with drift_check=false must opt out")
	}
}

func TestDriftCheckGlobalDisable(t *testing.T) {
	t.Parallel()
	cfg, err := Load(writeConfig(t, `
base_dir = "/opt/docker"
drift_check = false
[[stack]]
name = "s"
repo = "https://example.com/a.git"
`))
	if err != nil {
		t.Fatal(err)
	}
	if cfg.Stacks[0].DriftCheckEnabled() {
		t.Error("global drift_check=false must disable the stack too")
	}
}

func TestGlobalAndRepoHooksDefaultTrue(t *testing.T) {
	t.Parallel()
	cfg, err := Load(writeConfig(t, `
base_dir = "/opt/docker"
[hooks]
pre_deploy = ["/etc/plico/backup.sh"]
[[stack]]
name = "a"
repo = "https://example.com/a.git"
[[stack]]
name = "b"
repo = "https://example.com/b.git"
global_hooks = false
repo_hooks = false
`))
	if err != nil {
		t.Fatal(err)
	}
	if len(cfg.Hooks.PreDeploy) != 1 {
		t.Errorf("global pre_deploy not decoded: %v", cfg.Hooks.PreDeploy)
	}
	if !cfg.Stacks[0].GlobalHooksEnabled() || !cfg.Stacks[0].RepoHooksEnabled() {
		t.Error("unset toggles must default true")
	}
	if cfg.Stacks[1].GlobalHooksEnabled() || cfg.Stacks[1].RepoHooksEnabled() {
		t.Error("explicit false must opt out")
	}
}

func TestLoadErrors(t *testing.T) {
	t.Setenv("PLICO_TEST_TOKEN", "x")
	base := `
base_dir = "/opt/docker"
[[stack]]
name = "app"
repo = "https://example.com/repo.git"
`
	tests := []struct {
		name, content, wantErr string
	}{
		{"unknown key", base + "\nnot_a_key = true\n", "unknown key"},
		{"missing base_dir", strings.Replace(base, `base_dir = "/opt/docker"`, "", 1), "base_dir"},
		{"relative base_dir", strings.Replace(base, "/opt/docker", "opt/docker", 1), "absolute"},
		{"relative api socket", base + "\n[api]\nsocket = \"plico.sock\"\n", "api.socket must be an absolute path"},
		{"relative state file", "state_file = \"state.json\"\n" + base, "state_file must be an absolute path"},
		{"no stacks", `base_dir = "/opt/docker"`, "at least one"},
		{"duplicate names", base + "\n[[stack]]\nname = \"app\"\nrepo = \"https://x/y.git\"\n", "duplicate"},
		{"bad name", strings.Replace(base, `name = "app"`, `name = "-bad!"`, 1), "invalid name"},
		{"missing repo", strings.Replace(base, `repo = "https://example.com/repo.git"`, "", 1), "repo is required"},
		{"bad sops mode", base + "\nsops_mode = \"plain\"\n", "sops_mode"},
		{"absolute sops file", base + "\nsops_files = [\"/etc/passwd\"]\n", "repo-relative"},
		{"escaping compose file", base + "\ncompose_file = \"../../evil.yml\"\n", "escape"},
		{"poll too small", "poll_interval = \"1s\"\n" + base, ">= 5s"},
		{"bad timezone", "timezone = \"Mars/Olympus\"\n" + base, "timezone"},
		{"undefined env var", base + "\n[ntfy]\nurl = \"${PLICO_UNDEFINED_VAR_42}\"\n", "PLICO_UNDEFINED_VAR_42"},
		{"negative max_concurrent_deploys", "max_concurrent_deploys = -1\n" + base, ">= 1"},
		{"traversal sops segment", base + "\nsops_files = [\"a/../../evil.env\"]\n", "repo-relative"},
		{"absolute path", base + "\npath = \"/etc\"\n", "repo-relative subdirectory"},
		{"escaping path", base + "\npath = \"../../evil\"\n", "repo-relative subdirectory"},
		{"traversal path segment", base + "\npath = \"a/../../evil\"\n", "repo-relative subdirectory"},
		{"drift_interval too small", "drift_interval = \"1s\"\n" + base, "drift_interval must be >= 5s"},
		{"non-absolute global pre-hook", base + "\n[hooks]\npre_deploy = [\"rel/x.sh\"]\n", "absolute path"},
		{"non-absolute global post-hook", base + "\n[hooks]\npost_deploy = [\"rel/y.sh\"]\n", "absolute path"},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			_, err := Load(writeConfig(t, tt.content))
			if err == nil {
				t.Fatalf("want error containing %q, got nil", tt.wantErr)
			}
			if !strings.Contains(err.Error(), tt.wantErr) {
				t.Fatalf("error %q does not contain %q", err, tt.wantErr)
			}
		})
	}
}

func TestExplicitStateFile(t *testing.T) {
	t.Parallel()
	cfg, err := Load(writeConfig(t, `
base_dir = "/opt/docker"
state_file = "/var/lib/plico/state.json"
[[stack]]
name = "app"
repo = "https://example.com/repo.git"
`))
	if err != nil {
		t.Fatal(err)
	}
	if cfg.StateFile != "/var/lib/plico/state.json" {
		t.Errorf("state_file = %q", cfg.StateFile)
	}
}

func TestScheduleInheritanceAndOptOut(t *testing.T) {
	t.Parallel()
	cfg := `
base_dir = "/opt/docker"
schedule = "0 22 * * *"
window = "2h"

[[stack]]
name = "inherits"
repo = "https://example.com/a.git"

[[stack]]
name = "overrides"
repo = "https://example.com/b.git"
schedule = "0 4 * * *"
window = "30m"

[[stack]]
name = "optout"
repo = "https://example.com/c.git"
schedule = "@poll"
`
	c, err := Load(writeConfig(t, cfg))
	if err != nil {
		t.Fatal(err)
	}
	if got := c.Stacks[0]; got.Schedule != "0 22 * * *" || got.Window.Duration != 2*time.Hour {
		t.Errorf("inherits: schedule=%q window=%s", got.Schedule, got.Window.Duration)
	}
	if got := c.Stacks[1]; got.Schedule != "0 4 * * *" || got.Window.Duration != 30*time.Minute {
		t.Errorf("overrides: schedule=%q window=%s", got.Schedule, got.Window.Duration)
	}
	if got := c.Stacks[2]; got.Schedule != "" {
		t.Errorf("@poll must opt out of the global schedule, got %q", got.Schedule)
	}
}

func TestScheduleValidation(t *testing.T) {
	t.Parallel()
	base := `
base_dir = "/opt/docker"
[[stack]]
name = "app"
repo = "https://example.com/repo.git"
`
	if _, err := Load(writeConfig(t, base+"\nschedule = \"not a cron\"\n")); err == nil {
		t.Error("invalid stack schedule must fail validation")
	}
	if _, err := Load(writeConfig(t, "schedule = \"61 4 * * *\"\n"+base)); err == nil {
		t.Error("invalid global schedule must fail validation")
	}
	for _, ok := range []string{"0 4 * * *", "@daily", "@every 6h", "*/15 8-18 * * 1-5"} {
		if _, err := Load(writeConfig(t, base+"\nschedule = \""+ok+"\"\n")); err != nil {
			t.Errorf("schedule %q should be valid: %v", ok, err)
		}
	}

	// Syntactically valid but never-firing expressions (Feb 30) would give
	// the scheduler zero times: rejected at load.
	_, err := Load(writeConfig(t, base+"\nschedule = \"0 0 30 2 *\"\n"))
	if err == nil || !strings.Contains(err.Error(), "never fires") {
		t.Errorf("never-firing schedule must fail validation, got %v", err)
	}

	// Windows are validated at their own level (the error must blame the
	// right section) and even without a schedule.
	_, err = Load(writeConfig(t, "window = \"-30m\"\nschedule = \"0 4 * * *\"\n"+base))
	if err == nil || strings.Contains(err.Error(), "stack") {
		t.Errorf("negative global window must blame the global section, got %v", err)
	}
	if _, err := Load(writeConfig(t, base+"\nwindow = \"-30m\"\nschedule = \"@poll\"\n")); err == nil {
		t.Error("negative stack window must fail even with schedule = \"@poll\"")
	}
}

func TestRegistryAuthParsingAndValidation(t *testing.T) {
	t.Setenv("PLICO_TEST_REG_TOKEN", "ghp_reg_123")
	base := `
base_dir = "/opt/docker"
[[stack]]
name = "app"
repo = "https://example.com/repo.git"
`
	// Valid: per-host username/password, password via ${ENV} interpolation.
	cfg, err := Load(writeConfig(t, base+`
[registry.auths."ghcr.io"]
username = "deploy-bot"
password = "${PLICO_TEST_REG_TOKEN}"
`))
	if err != nil {
		t.Fatalf("valid registry auth should load: %v", err)
	}
	got := cfg.Registry.Auths["ghcr.io"]
	if got.Username != "deploy-bot" {
		t.Errorf("username = %q", got.Username)
	}
	if got.Password != "ghp_reg_123" {
		t.Errorf("password interpolation failed: %q", got.Password)
	}

	// Fail loudly: a declared registry with a missing credential is not skipped.
	if _, err := Load(writeConfig(t, base+`
[registry.auths."ghcr.io"]
username = "deploy-bot"
`)); err == nil {
		t.Error("registry auth without a password must fail validation")
	}
	if _, err := Load(writeConfig(t, base+`
[registry.auths."ghcr.io"]
password = "x"
`)); err == nil {
		t.Error("registry auth without a username must fail validation")
	}

	// Two hosts that normalise to the same registry would collapse to one
	// credHelpers route and pick a credential non-deterministically: rejected.
	if _, err := Load(writeConfig(t, base+`
[registry.auths."docker.io"]
username = "a"
password = "1"
[registry.auths."index.docker.io"]
username = "b"
password = "2"
`)); err == nil {
		t.Error("colliding registry hosts must fail validation")
	}
}

func TestCanonicalRegistryHost(t *testing.T) {
	t.Parallel()
	cases := map[string]string{
		"ghcr.io":                     "ghcr.io",
		"GHCR.IO":                     "ghcr.io",
		"https://ghcr.io/v2/":         "ghcr.io",
		"registry.example.com:5000":   "registry.example.com:5000",
		"docker.io":                   "docker.io",
		"index.docker.io":             "docker.io",
		"https://index.docker.io/v1/": "docker.io",
	}
	for in, want := range cases {
		if got := CanonicalRegistryHost(in); got != want {
			t.Errorf("CanonicalRegistryHost(%q) = %q, want %q", in, got, want)
		}
	}
}

func TestHeartbeatConfig(t *testing.T) {
	t.Parallel()
	base := `
base_dir = "/opt/docker"
[[stack]]
name = "app"
repo = "https://example.com/repo.git"
`
	// Default interval applied when a URL is set.
	c, err := Load(writeConfig(t, base+"\n[heartbeat]\nurl = \"https://kuma.example.com/api/push/abc\"\n"))
	if err != nil {
		t.Fatal(err)
	}
	if c.Heartbeat.IntervalOr(0) != 30*time.Second {
		t.Errorf("heartbeat interval default = %s, want 30s", c.Heartbeat.IntervalOr(0))
	}
	// An explicit 0 is a typo, not "use the default": it must be rejected,
	// not silently coerced to 30s.
	if _, err := Load(writeConfig(t, base+"\n[heartbeat]\nurl = \"https://k/x\"\ninterval = \"0s\"\n")); err == nil {
		t.Error("explicit heartbeat interval of 0 must fail validation, not default to 30s")
	}
	// Empty URL = disabled, no error, no default interval imposed.
	if c2, err := Load(writeConfig(t, base)); err != nil || c2.Heartbeat.URL != "" {
		t.Errorf("no heartbeat block should be valid and disabled: %v", err)
	}
	// Non-http(s) URL rejected.
	if _, err := Load(writeConfig(t, base+"\n[heartbeat]\nurl = \"/relative/push\"\n")); err == nil {
		t.Error("non-http(s) heartbeat url must fail validation")
	}
	// Interval below the floor rejected.
	if _, err := Load(writeConfig(t, base+"\n[heartbeat]\nurl = \"https://k/x\"\ninterval = \"1s\"\n")); err == nil {
		t.Error("heartbeat interval < 5s must fail validation")
	}
}

func TestNotifierValidation(t *testing.T) {
	t.Parallel()
	base := `
base_dir = "/opt/docker"
[[stack]]
name = "app"
repo = "https://example.com/repo.git"
`
	// A scheme-less webhook URL would fail on every send, silently.
	if _, err := Load(writeConfig(t, base+"\n[[webhook]]\nurl = \"/services/T00/B00/xxx\"\n")); err == nil {
		t.Error("scheme-less webhook url must fail validation")
	}
	// SMTP port out of range.
	if _, err := Load(writeConfig(t, base+"\n[smtp]\nhost = \"mail.example.com\"\nport = 70000\nfrom = \"a@b.c\"\nto = [\"o@b.c\"]\n")); err == nil {
		t.Error("smtp port out of range must fail validation")
	}
	// "all" mixed with names is fine.
	if _, err := Load(writeConfig(t, base+"\n[ntfy]\nurl = \"https://ntfy.sh/x\"\nevents = [\"all\", \"deploy_start\"]\n")); err != nil {
		t.Errorf("events with 'all' should be valid: %v", err)
	}
	// Unknown event names rejected.
	if _, err := Load(writeConfig(t, base+"\n[ntfy]\nurl = \"https://ntfy.sh/x\"\nevents = [\"deploy_sucess\"]\n")); err == nil {
		t.Error("unknown event must fail validation")
	}
}

func TestDoubleDotsInFilenamesAreValid(t *testing.T) {
	t.Parallel()
	cfg := `
base_dir = "/opt/docker"
[[stack]]
name = "app"
repo = "https://example.com/repo.git"
compose_file = "docker-compose..prod.yml"
sops_files = ["secrets..enc.env"]
`
	if _, err := Load(writeConfig(t, cfg)); err != nil {
		t.Fatalf("filenames containing '..' must be valid: %v", err)
	}
}

func TestCommentedEnvVarDoesNotBlockStartup(t *testing.T) {
	t.Parallel()
	cfg := `
base_dir = "/opt/docker"
# token = "${PLICO_SURELY_UNSET_VAR}"
[[stack]]
name = "app"  # inline comment with ${PLICO_SURELY_UNSET_TOO}
repo = "https://example.com/repo.git"
`
	if _, err := Load(writeConfig(t, cfg)); err != nil {
		t.Fatalf("unset var in a comment must not be fatal: %v", err)
	}
}

func TestInterpolate(t *testing.T) {
	t.Setenv("PLICO_A", "va")
	tests := []struct {
		in, want string
		wantErr  bool
	}{
		{"x = \"${PLICO_A}\"", "x = \"va\"", false},
		{"x = \"$${PLICO_A}\"", "x = \"${PLICO_A}\"", false}, // escape
		{"x = \"$PLICO_A\"", "x = \"$PLICO_A\"", false},      // bare $VAR untouched
		{"x = \"${PLICO_MISSING_XYZ}\"", "", true},
		{"# x = \"${PLICO_MISSING_XYZ}\"", "# x = \"${PLICO_MISSING_XYZ}\"", false}, // full-line comment
		{"x = \"${PLICO_A}\" # ${PLICO_MISSING_XYZ}", "x = \"va\" # ${PLICO_MISSING_XYZ}", false},
		{"x = \"a#${PLICO_A}\"", "x = \"a#va\"", false},             // '#' inside a basic string is not a comment
		{"x = 'lit#${PLICO_A}'", "x = 'lit#va'", false},             // '#' inside a literal string either
		{"x = \"esc\\\"#${PLICO_A}\"", "x = \"esc\\\"#va\"", false}, // escaped quote does not end the string
	}
	for _, tt := range tests {
		got, err := Interpolate(tt.in)
		if tt.wantErr != (err != nil) {
			t.Errorf("Interpolate(%q) err = %v, wantErr %v", tt.in, err, tt.wantErr)
			continue
		}
		if !tt.wantErr && got != tt.want {
			t.Errorf("Interpolate(%q) = %q, want %q", tt.in, got, tt.want)
		}
	}
}
