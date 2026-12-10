package main

import (
	"bytes"
	"context"
	"crypto/x509"
	"flag"
	"fmt"
	"log"
	"os"
	"os/exec"
	"os/user"
	"path/filepath"
	"strconv"
	"strings"
	"time"
)

const (
	defaultIMDSEndpoint       = "http://169.254.169.254"
	defaultWorkDir            = "/var/lib/rolaunch"
	defaultIdentityName       = "instance-identity.json"
	defaultUserDataName       = "user-data.sh"
	defaultDoneMarkerName     = "runs-on-user-data.done"
	defaultUbuntuUser         = "ubuntu"
	defaultRootUser           = "root"
	defaultHostKeyPath        = "/etc/ssh/ssh_host_ed25519_key"
	defaultResolverConfigPath = "/etc/resolv.conf"
	defaultEC2Resolver        = "169.254.169.253"
	defaultTimingsPath        = defaultWorkDir + "/timings.json"
	defaultRunnerHome         = "/home/runner"
	defaultReadinessTimeout    = 3 * time.Minute
	defaultReadinessInterval   = 10 * time.Millisecond
	defaultRootResizeTimeout   = 3 * time.Minute
	runnerPrefetchTimeout      = 30 * time.Second
	defaultRunnerPrefetchDelay = 300 * time.Millisecond
)

type launchMode string

const (
	launchModeMinimal launchMode = "minimal"
	launchModeFull    launchMode = "full"
	defaultLaunchMode            = launchModeMinimal
)

// NOTE: cloud-initramfs-growroot and cloud-guest-utils are still useful if root-volume resize
// support is required later, even if they are not part of this first iteration.
type config struct {
	imdsBase     string
	timeout      time.Duration
	workDir      string
	identityPath string
	userDataPath string
	doneMarker   string
	timingsPath  string
	mode         launchMode
}

type authorizedKeysTarget struct {
	userName string
	sshDir   string
	path     string
	uid      int
	gid      int
}

type instanceIdentity struct {
	DevpayProductCodes      []string  `json:"devpayProductCodes,omitempty"`
	MarketplaceProductCodes []string  `json:"marketplaceProductCodes,omitempty"`
	AvailabilityZone        string    `json:"availabilityZone"`
	PrivateIP               string    `json:"privateIp"`
	LocalHostname           string    `json:"localHostname,omitempty"`
	Version                 string    `json:"version,omitempty"`
	Region                  string    `json:"region"`
	InstanceID              string    `json:"instanceId"`
	BillingProducts         []string  `json:"billingProducts,omitempty"`
	InstanceType            string    `json:"instanceType"`
	AccountID               string    `json:"accountId,omitempty"`
	PendingTime             time.Time `json:"pendingTime"`
	ImageID                 string    `json:"imageId"`
	KernelID                string    `json:"kernelId,omitempty"`
	RamdiskID               string    `json:"ramdiskId,omitempty"`
	Architecture            string    `json:"architecture"`
	PublicIPv4              *string   `json:"publicIpv4,omitempty"`
	InstanceLifecycle       *string   `json:"instanceLifecycle,omitempty"`
}

type taskResult[T any] struct {
	value T
	err   error
}

type asyncResult[T any] struct {
	ch <-chan taskResult[T]
}

type launcherOps struct {
	ensureHostKey               func() error
	prefetchRunner              func(context.Context) (int64, error)
	runnerPrefetchDelay         time.Duration
	makeWorkDir                 func(string) error
	ensureResolverConfig        func(string) error
	waitForInstanceIdentity     func(context.Context, config) (instanceIdentity, error)
	configureInstanceHostname   func(instanceIdentity) error
	enrichInstanceIdentity      func(context.Context, config, instanceIdentity) (instanceIdentity, error)
	fetchUserData               func(context.Context, config) ([]byte, error)
	fetchTemporaryPublicKey     func(context.Context, config) ([]byte, error)
	warmTLS                     func()
	warmS3Client                func(context.Context, config, string)
	prefetchMatchingBootstrap   func(context.Context, config, string, []byte) (bool, error)
	prefetchAgentConfigFiles    func(context.Context, config, instanceIdentity, []byte) error
	markerMatchesInstance       func(string, string) (bool, error)
	installAuthorizedKey        func([]byte) error
	prepareUserData             func(string, []byte) error
	executeUserData             func(context.Context, config) error
	markDone                    func(string, string) error
	startRootFilesystemResize   func(context.Context) <-chan rootResizeResult
	waitForRootFilesystemResize func(<-chan rootResizeResult) bool
}

func defaultLauncherOps() launcherOps {
	awsState := newAWSState()
	return launcherOps{
		ensureHostKey:        ensureHostKey,
		prefetchRunner:       func(ctx context.Context) (int64, error) { return prefetchRunnerFiles(ctx, defaultRunnerHome) },
		runnerPrefetchDelay:  defaultRunnerPrefetchDelay,
		makeWorkDir:          func(path string) error { return os.MkdirAll(path, 0o700) },
		ensureResolverConfig: ensureResolverConfig,
		waitForInstanceIdentity: func(ctx context.Context, cfg config) (instanceIdentity, error) {
			return awsState.waitForReadinessAndFetchIdentity(ctx, cfg)
		},
		configureInstanceHostname: configureInstanceHostname,
		enrichInstanceIdentity: func(ctx context.Context, cfg config, identity instanceIdentity) (instanceIdentity, error) {
			return awsState.enrichOptionalInstanceIdentity(ctx, cfg, identity)
		},
		fetchUserData: func(ctx context.Context, cfg config) ([]byte, error) {
			return awsState.fetchUserData(ctx, cfg)
		},
		fetchTemporaryPublicKey: func(ctx context.Context, cfg config) ([]byte, error) {
			return awsState.fetchTemporaryPublicKey(ctx, cfg)
		},
		warmTLS: func() {
			_, _ = x509.SystemCertPool()
		},
		warmS3Client: func(ctx context.Context, cfg config, region string) {
			awsState.warmS3Client(ctx, cfg, region)
		},
		prefetchMatchingBootstrap: func(ctx context.Context, cfg config, region string, raw []byte) (bool, error) {
			return awsState.prefetchMatchingBootstrap(ctx, cfg, region, raw)
		},
		prefetchAgentConfigFiles: func(ctx context.Context, cfg config, identity instanceIdentity, raw []byte) error {
			return awsState.prefetchAgentConfigFiles(ctx, cfg, identity, raw)
		},
		markerMatchesInstance:       markerMatchesInstance,
		installAuthorizedKey:        installAuthorizedKey,
		prepareUserData:             prepareUserData,
		executeUserData:             executeUserDataScript,
		markDone:                    markDone,
		startRootFilesystemResize:   startRootFilesystemResize,
		waitForRootFilesystemResize: waitForRootFilesystemResize,
	}
}

func main() {
	var (
		imdsEndpoint = flag.String("imds", defaultIMDSEndpoint, "IMDS endpoint")
		timeout      = flag.Duration("timeout", defaultReadinessTimeout, "total startup timeout for waiting on network+IMDS")
		workDir      = flag.String("workdir", defaultWorkDir, "working directory for userdata artifacts")
		modeValue    = flag.String("mode", string(defaultLaunchMode), "launch mode: minimal or full")
	)
	flag.Parse()
	mode, err := parseLaunchMode(*modeValue)
	if err != nil {
		log.Fatalf("invalid launch mode: %v", err)
	}

	cfg := config{
		imdsBase:     *imdsEndpoint,
		timeout:      *timeout,
		workDir:      *workDir,
		identityPath: filepath.Join(*workDir, defaultIdentityName),
		userDataPath: filepath.Join(*workDir, defaultUserDataName),
		doneMarker:   filepath.Join(*workDir, defaultDoneMarkerName),
		timingsPath:  defaultTimingsPath,
		mode:         mode,
	}

	ctx, cancel := context.WithTimeout(context.Background(), cfg.timeout)
	err = run(ctx, cfg)
	cancel()
	if err != nil {
		log.Fatalf("rolaunch failed: %v", err)
	}
}

func parseLaunchMode(value string) (launchMode, error) {
	mode := launchMode(value)
	switch mode {
	case launchModeMinimal, launchModeFull:
		return mode, nil
	default:
		return "", fmt.Errorf("must be %q or %q, got %q", launchModeMinimal, launchModeFull, value)
	}
}

func (cfg config) isFullMode() bool {
	return cfg.mode == launchModeFull
}

func run(ctx context.Context, cfg config) error {
	return runWithOps(ctx, cfg, defaultLauncherOps())
}

func runWithOps(ctx context.Context, cfg config, ops launcherOps) error {
	recorder := newTimingRecorder()
	recorder.add("rolaunch.started")
	persistTimingMilestones(recorder, cfg.timingsPath)
	defer func() {
		persistTimingMilestones(recorder, cfg.timingsPath)
	}()

	// Pre-parse system CA certificates while waiting for IMDS so the first S3
	// TLS handshake does not pay cold cert-pool parsing on the critical path.
	if ops.warmTLS != nil {
		go ops.warmTLS()
	}

	rootResizeDone := ops.startRootFilesystemResize(ctx)

	hostKeyTask := startAsyncTask(func() error {
		if err := ops.ensureHostKey(); err != nil {
			return err
		}
		recorder.add("rolaunch.host-key-ready")
		return nil
	})
	workDirTask := startAsyncTask(func() error {
		if err := ops.makeWorkDir(cfg.workDir); err != nil {
			return fmt.Errorf("create workdir: %w", err)
		}
		return nil
	})
	resolverTask := startAsyncTask(func() error {
		if cfg.isFullMode() {
			return nil
		}
		return ops.ensureResolverConfig(defaultResolverConfigPath)
	})
	identityTask := startAsync(func() (instanceIdentity, error) {
		identity, err := ops.waitForInstanceIdentity(ctx, cfg)
		if err == nil {
			recorder.add("rolaunch.imds-ready")
			recorder.add("rolaunch.identity-ready")
		}
		return identity, err
	})

	identity, err := identityTask.wait()
	if err != nil {
		return fmt.Errorf("discover instance identity: %w", err)
	}
	localPrepTasks := []asyncResult[struct{}]{hostKeyTask, workDirTask, resolverTask}
	if cfg.isFullMode() {
		localPrepTasks = append(localPrepTasks, startAsyncTask(func() error {
			if err := ops.configureInstanceHostname(identity); err != nil {
				return fmt.Errorf("configure instance hostname: %w", err)
			}
			return nil
		}))
	}
	optionalIdentityTask := startAsync(func() (instanceIdentity, error) {
		return ops.enrichInstanceIdentity(ctx, cfg, identity)
	})

	persistIdentity := func() {
		persistedIdentity := identity
		if enrichedIdentity, err := optionalIdentityTask.wait(); err != nil {
			log.Printf("warning: failed to enrich optional instance metadata: %v", err)
		} else {
			persistedIdentity = enrichedIdentity
		}
		if err := saveInstanceIdentity(cfg.identityPath, persistedIdentity); err != nil {
			log.Printf("warning: failed to persist instance identity to %s: %v", cfg.identityPath, err)
		}
	}

	alreadyProcessed, err := ops.markerMatchesInstance(cfg.doneMarker, identity.InstanceID)
	if err != nil {
		return err
	}
	if alreadyProcessed {
		if err := waitAllTasks(localPrepTasks...); err != nil {
			return err
		}
		persistIdentity()
		if ops.waitForRootFilesystemResize(rootResizeDone) {
			recorder.add("rolaunch.root-resize-finished")
		}
		recorder.add("rolaunch.userdata-skipped")
		log.Printf("userdata already processed for instance %s, skipping", identity.InstanceID)
		recorder.add("rolaunch.done")
		persistTimingMilestones(recorder, cfg.timingsPath)
		runRunnerPrefetch(ctx, recorder, 0, ops.prefetchRunner)
		return nil
	}

	if ops.warmS3Client != nil {
		go ops.warmS3Client(ctx, cfg, identity.Region)
	}

	userDataTask := startAsync(func() ([]byte, error) {
		return ops.fetchUserData(ctx, cfg)
	})
	publicKeyTask := startAsync(func() ([]byte, error) {
		key, err := ops.fetchTemporaryPublicKey(ctx, cfg)
		if err != nil {
			return nil, fmt.Errorf("read metadata temporary public key: %w", err)
		}
		return key, nil
	})

	rawUserData, err := userDataTask.wait()
	if err != nil {
		return err
	}
	normalizedUserData := normalizeUserData(rawUserData)
	if len(normalizedUserData) > 0 {
		agentConfigPrefetchTask := startAsyncTask(func() error {
			return ops.prefetchAgentConfigFiles(ctx, cfg, identity, normalizedUserData)
		})
		defer func() {
			if _, err := agentConfigPrefetchTask.wait(); err != nil {
				log.Printf("warning: failed to prefetch agent config files: %v", err)
			}
		}()
	}
	prefetchTask := startAsync(func() (bool, error) {
		if len(normalizedUserData) == 0 {
			return false, nil
		}
		return ops.prefetchMatchingBootstrap(ctx, cfg, identity.Region, normalizedUserData)
	})

	publicKey, err := publicKeyTask.wait()
	if err != nil {
		return err
	}
	if err := waitAllTasks(localPrepTasks...); err != nil {
		return err
	}
	persistIdentity()

	applyTasks := []asyncResult[struct{}]{
		startAsyncTask(func() error {
			return ops.installAuthorizedKey(publicKey)
		}),
	}
	if len(normalizedUserData) > 0 {
		applyTasks = append(applyTasks, startAsyncTask(func() error {
			return ops.prepareUserData(cfg.userDataPath, normalizedUserData)
		}))
	}
	if err := waitAllTasks(applyTasks...); err != nil {
		return err
	}
	// The prefetch only saves the user data bootstrap from downloading the
	// agent itself, so its failure must not keep the user data from running.
	if prefetchedBootstrap, err := prefetchTask.wait(); err != nil {
		log.Printf("warning: failed to prefetch RunsOn agent, userdata will download it: %v", err)
	} else if prefetchedBootstrap {
		recorder.add("rolaunch.agent-prefetched")
	}
	recorder.add("rolaunch.bootstrap-ready")
	if cfg.isFullMode() && ops.waitForRootFilesystemResize(rootResizeDone) {
		recorder.add("rolaunch.root-resize-finished")
	}

	if len(normalizedUserData) == 0 {
		if !cfg.isFullMode() && ops.waitForRootFilesystemResize(rootResizeDone) {
			recorder.add("rolaunch.root-resize-finished")
		}
		recorder.add("rolaunch.userdata-skipped")
		if err := ops.markDone(cfg.doneMarker, identity.InstanceID); err != nil {
			return err
		}
		log.Printf("empty or unavailable userdata, nothing to execute")
		recorder.add("rolaunch.done")
		persistTimingMilestones(recorder, cfg.timingsPath)
		runRunnerPrefetch(ctx, recorder, 0, ops.prefetchRunner)
		return nil
	}

	log.Printf("executing shell userdata: %s", cfg.userDataPath)
	recorder.add("rolaunch.userdata-started")
	userDataCtx := ctx
	if cfg.isFullMode() {
		userDataCtx = context.WithoutCancel(ctx)
	}
	err = ops.executeUserData(userDataCtx, cfg)
	if err == nil {
		recorder.add("rolaunch.userdata-finished")
	}
	if !cfg.isFullMode() && ops.waitForRootFilesystemResize(rootResizeDone) {
		recorder.add("rolaunch.root-resize-finished")
	}
	if err != nil {
		if !cfg.isFullMode() && ctx.Err() != nil {
			return fmt.Errorf("executing userdata script: %w", ctx.Err())
		}
		return fmt.Errorf("executing userdata script: %w", err)
	}

	if err := ops.markDone(cfg.doneMarker, identity.InstanceID); err != nil {
		return err
	}

	log.Printf("userdata processed successfully")
	recorder.add("rolaunch.done")
	// Persist launch milestones before warming the runner directory so
	// rolaunch.done reflects true launch completion and the agent immediately
	// observes it while runner files warm without contending with startup.
	persistTimingMilestones(recorder, cfg.timingsPath)
	runRunnerPrefetch(ctx, recorder, ops.runnerPrefetchDelay, ops.prefetchRunner)
	return nil
}

// runRunnerPrefetch warms the runner directory in the page cache after user
// data has kicked off the agent service, so 32-worker snapshot reads do not
// contend with DHCP, IMDS, S3 agent prefetch, or agent startup. File I/O may
// outlive the context, so bound the wait separately.
func runRunnerPrefetch(ctx context.Context, recorder *timingRecorder, delay time.Duration, prefetch func(context.Context) (int64, error)) {
	if prefetch == nil {
		return
	}
	if delay > 0 {
		time.Sleep(delay)
	}
	prefetchCtx, cancelPrefetch := context.WithTimeout(context.WithoutCancel(ctx), runnerPrefetchTimeout)
	defer cancelPrefetch()
	prefetchDone := make(chan struct{})
	go func() {
		defer close(prefetchDone)
		started := time.Now()
		read, err := prefetch(prefetchCtx)
		finished := time.Now()
		if err != nil {
			log.Printf("warning: runner prefetch stopped after %d bytes: %v", read, err)
			return
		}
		if read > 0 {
			recorder.add("rolaunch.runner-prefetched", finished)
			log.Printf("prefetched %d MiB of runner files in %s", read>>20, finished.Sub(started).Round(time.Millisecond))
		}
	}()
	select {
	case <-prefetchDone:
	case <-prefetchCtx.Done():
	}
}

func startAsync[T any](fn func() (T, error)) asyncResult[T] {
	ch := make(chan taskResult[T], 1)
	go func() {
		value, err := fn()
		ch <- taskResult[T]{value: value, err: err}
		close(ch)
	}()
	return asyncResult[T]{ch: ch}
}

func startAsyncTask(fn func() error) asyncResult[struct{}] {
	return startAsync(func() (struct{}, error) {
		return struct{}{}, fn()
	})
}

func (r asyncResult[T]) wait() (T, error) {
	result := <-r.ch
	return result.value, result.err
}

func waitAllTasks(tasks ...asyncResult[struct{}]) error {
	var firstErr error
	for _, task := range tasks {
		if _, err := task.wait(); err != nil && firstErr == nil {
			firstErr = err
		}
	}
	return firstErr
}

func ensureHostKey() error {
	if _, err := os.Stat(defaultHostKeyPath); err == nil {
		return nil
	} else if !os.IsNotExist(err) {
		return fmt.Errorf("check existing ssh host key: %w", err)
	}

	hostKeyDir := filepath.Dir(defaultHostKeyPath)
	if err := os.MkdirAll(hostKeyDir, 0o755); err != nil {
		return fmt.Errorf("create host key directory: %w", err)
	}

	log.Printf("generating host key at %s", defaultHostKeyPath)
	cmd := exec.Command("ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", defaultHostKeyPath)
	cmd.Stdout = os.Stdout
	cmd.Stderr = os.Stderr
	if err := cmd.Run(); err != nil {
		return fmt.Errorf("generate ssh host key (%s): %w", defaultHostKeyPath, err)
	}
	return nil
}

func ensureResolverConfig(path string) error {
	current, err := os.ReadFile(path)
	if err == nil && resolverConfigHasEC2Resolver(current) {
		return nil
	}
	if err != nil && !os.IsNotExist(err) {
		return fmt.Errorf("read resolver config (%s): %w", path, err)
	}

	const configBody = "nameserver " + defaultEC2Resolver + "\noptions timeout:1 attempts:5\n"
	if err := os.WriteFile(path, []byte(configBody), 0o644); err != nil {
		return fmt.Errorf("write resolver config (%s): %w", path, err)
	}

	log.Printf("configured resolver %s via %s", defaultEC2Resolver, path)
	return nil
}

func resolverConfigHasEC2Resolver(raw []byte) bool {
	for _, line := range strings.Split(string(raw), "\n") {
		fields := strings.Fields(strings.TrimSpace(line))
		if len(fields) >= 2 && fields[0] == "nameserver" && fields[1] == defaultEC2Resolver {
			return true
		}
	}
	return false
}

func installAuthorizedKey(key []byte) error {
	if len(key) == 0 {
		return nil
	}
	key = bytes.TrimSpace(key)
	if len(key) == 0 {
		return nil
	}

	target, err := resolveAuthorizedKeysTarget()
	if err != nil {
		return err
	}

	if err := os.MkdirAll(target.sshDir, 0o700); err != nil {
		return fmt.Errorf("create %s ssh dir: %w", target.userName, err)
	}
	if err := os.Chown(target.sshDir, target.uid, target.gid); err != nil {
		return fmt.Errorf("chown %s ssh dir: %w", target.userName, err)
	}

	existing, err := os.ReadFile(target.path)
	if err != nil && !os.IsNotExist(err) {
		return fmt.Errorf("read authorized_keys: %w", err)
	}

	keyLine := string(key)
	if hasAuthorizedKey(existing, keyLine) {
		return nil
	}

	existing = bytes.TrimRight(existing, "\n")
	if len(existing) > 0 {
		existing = append(existing, '\n')
	}
	updated := append(existing, key...)
	updated = append(updated, '\n')

	if err := os.WriteFile(target.path, updated, 0o600); err != nil {
		return fmt.Errorf("write authorized_keys: %w", err)
	}
	if err := os.Chown(target.path, target.uid, target.gid); err != nil {
		return fmt.Errorf("chown authorized_keys: %w", err)
	}
	return nil
}

func prepareUserData(path string, raw []byte) error {
	if err := validateShellScript(raw); err != nil {
		return fmt.Errorf("unsupported userdata format: %w", err)
	}
	if err := writeScript(path, raw); err != nil {
		return err
	}
	return nil
}

func executeUserDataScript(ctx context.Context, cfg config) error {
	cmd := exec.CommandContext(ctx, cfg.userDataPath)
	cmd.Env = os.Environ()
	cmd.Stdout = os.Stdout
	cmd.Stderr = os.Stderr
	return cmd.Run()
}

func resolveAuthorizedKeysTarget() (authorizedKeysTarget, error) {
	target, err := lookupAuthorizedKeysTarget(defaultUbuntuUser)
	if err == nil {
		return target, nil
	}
	if _, ok := err.(user.UnknownUserError); !ok {
		return authorizedKeysTarget{}, fmt.Errorf("lookup ubuntu user: %w", err)
	}
	return lookupAuthorizedKeysTarget(defaultRootUser)
}

func lookupAuthorizedKeysTarget(name string) (authorizedKeysTarget, error) {
	account, err := user.Lookup(name)
	if err != nil {
		return authorizedKeysTarget{}, err
	}

	uid, err := strconv.Atoi(account.Uid)
	if err != nil {
		return authorizedKeysTarget{}, fmt.Errorf("parse %s uid %q: %w", name, account.Uid, err)
	}
	gid, err := strconv.Atoi(account.Gid)
	if err != nil {
		return authorizedKeysTarget{}, fmt.Errorf("parse %s gid %q: %w", name, account.Gid, err)
	}

	sshDir := filepath.Join(account.HomeDir, ".ssh")
	return authorizedKeysTarget{
		userName: name,
		sshDir:   sshDir,
		path:     filepath.Join(sshDir, "authorized_keys"),
		uid:      uid,
		gid:      gid,
	}, nil
}

func hasAuthorizedKey(existing []byte, candidate string) bool {
	candidate = strings.TrimSpace(candidate)
	if candidate == "" {
		return true
	}
	for _, line := range strings.Split(string(existing), "\n") {
		if strings.TrimSpace(line) == candidate {
			return true
		}
	}
	return false
}

func normalizeUserData(raw []byte) []byte {
	raw = bytes.TrimSuffix(raw, []byte{0})
	raw = bytes.TrimPrefix(raw, []byte{0xef, 0xbb, 0xbf})
	return bytes.TrimSpace(raw)
}

func validateShellScript(raw []byte) error {
	if len(raw) == 0 {
		return fmt.Errorf("empty userdata payload")
	}
	if len(raw) < 2 || raw[0] != '#' || raw[1] != '!' {
		return fmt.Errorf("script must start with #!")
	}
	return nil
}

func writeScript(path string, raw []byte) error {
	if err := os.WriteFile(path, raw, 0o700); err != nil {
		return fmt.Errorf("write userdata script: %w", err)
	}
	if err := os.Chmod(path, 0o700); err != nil {
		return fmt.Errorf("chmod userdata script: %w", err)
	}
	return nil
}

func markerMatchesInstance(path string, instanceID string) (bool, error) {
	raw, err := os.ReadFile(path)
	if err != nil {
		if os.IsNotExist(err) {
			return false, nil
		}
		return false, fmt.Errorf("read done marker: %w", err)
	}

	markedInstanceID := strings.TrimSpace(string(raw))
	if markedInstanceID == "" || markedInstanceID == "done" {
		log.Printf("ignoring legacy or empty done marker at %s", path)
		return false, nil
	}
	return markedInstanceID == instanceID, nil
}

func markDone(path string, instanceID string) error {
	return os.WriteFile(path, []byte(instanceID+"\n"), 0o600)
}
