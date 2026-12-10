package main

import (
	"bytes"
	"context"
	"encoding/binary"
	"encoding/json"
	"fmt"
	"log"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"testing/synctest"
	"time"
)

func TestResolverConfigHasEC2Resolver(t *testing.T) {
	t.Parallel()

	if !resolverConfigHasEC2Resolver([]byte("nameserver " + defaultEC2Resolver + "\n")) {
		t.Fatal("expected resolver config to detect EC2 resolver")
	}
	if resolverConfigHasEC2Resolver([]byte("nameserver 10.0.0.2\n")) {
		t.Fatal("expected non-EC2 resolver to be rejected")
	}
}

func TestEnsureResolverConfigRewritesUnexpectedResolver(t *testing.T) {
	t.Parallel()

	path := filepath.Join(t.TempDir(), "resolv.conf")
	if err := os.WriteFile(path, []byte("nameserver 10.0.0.2\n"), 0o644); err != nil {
		t.Fatalf("write test resolver config: %v", err)
	}

	if err := ensureResolverConfig(path); err != nil {
		t.Fatalf("ensureResolverConfig returned error: %v", err)
	}

	raw, err := os.ReadFile(path)
	if err != nil {
		t.Fatalf("read rewritten resolver config: %v", err)
	}

	want := "nameserver " + defaultEC2Resolver + "\noptions timeout:1 attempts:5\n"
	if got := string(raw); got != want {
		t.Fatalf("unexpected resolver config contents: %q", got)
	}
}

func TestRunFullModeSkipsResolverManagement(t *testing.T) {
	cfg := testConfig(t.TempDir())
	cfg.mode = launchModeFull
	ops := testLauncherOps()
	ops.ensureResolverConfig = func(string) error {
		return fmt.Errorf("resolver management must be disabled")
	}

	if err := runWithOps(context.Background(), cfg, ops); err != nil {
		t.Fatalf("runWithOps returned error: %v", err)
	}
}

func TestRunMinimalModeManagesResolver(t *testing.T) {
	cfg := testConfig(t.TempDir())
	ops := testLauncherOps()
	resolverManaged := make(chan struct{})
	ops.ensureResolverConfig = func(string) error {
		close(resolverManaged)
		return nil
	}

	if err := runWithOps(context.Background(), cfg, ops); err != nil {
		t.Fatalf("runWithOps returned error: %v", err)
	}
	waitForSignal(t, resolverManaged, "resolver management")
}

func TestParseLaunchMode(t *testing.T) {
	t.Parallel()

	for _, value := range []string{string(launchModeMinimal), string(launchModeFull)} {
		mode, err := parseLaunchMode(value)
		if err != nil {
			t.Fatalf("parseLaunchMode(%q) returned error: %v", value, err)
		}
		if mode != launchMode(value) {
			t.Fatalf("parseLaunchMode(%q) returned %q", value, mode)
		}
	}
	if _, err := parseLaunchMode(""); err == nil {
		t.Fatal("expected empty launch mode to be rejected")
	}
}

func TestDefaultAndZeroValueLaunchModesAreMinimal(t *testing.T) {
	t.Parallel()

	if defaultLaunchMode != launchModeMinimal {
		t.Fatalf("unexpected default launch mode %q", defaultLaunchMode)
	}
	if (config{}).isFullMode() {
		t.Fatal("zero-value config unexpectedly enables full mode")
	}
}

func TestRunFetchesIdentityWithoutWaitingForLocalPrep(t *testing.T) {
	cfg := testConfig(t.TempDir())
	ops := testLauncherOps()

	hostKeyRelease := make(chan struct{})
	hostKeyDone := make(chan struct{})
	identityStarted := make(chan struct{})

	ops.ensureHostKey = func() error {
		<-hostKeyRelease
		close(hostKeyDone)
		return nil
	}
	ops.waitForInstanceIdentity = func(context.Context, config) (instanceIdentity, error) {
		close(identityStarted)
		return instanceIdentity{InstanceID: "i-123", Region: "eu-west-3"}, nil
	}

	runDone := runAsync(func() error {
		return runWithOps(context.Background(), cfg, ops)
	})

	waitForSignal(t, identityStarted, "instance identity fetch start")
	assertNotSignaled(t, hostKeyDone, "host key completion")

	close(hostKeyRelease)
	if err := <-runDone; err != nil {
		t.Fatalf("runWithOps returned error: %v", err)
	}
}

func TestRunStartsMetadataFetchesAfterIdentity(t *testing.T) {
	cfg := testConfig(t.TempDir())
	ops := testLauncherOps()

	identityStarted := make(chan struct{})
	userDataStarted := make(chan struct{})
	publicKeyStarted := make(chan struct{})
	releaseIdentity := make(chan struct{})
	releaseMetadata := make(chan struct{})

	ops.waitForInstanceIdentity = func(context.Context, config) (instanceIdentity, error) {
		close(identityStarted)
		<-releaseIdentity
		return instanceIdentity{InstanceID: "i-123", Region: "eu-west-3"}, nil
	}
	ops.fetchUserData = func(context.Context, config) ([]byte, error) {
		close(userDataStarted)
		<-releaseMetadata
		return nil, nil
	}
	ops.fetchTemporaryPublicKey = func(context.Context, config) ([]byte, error) {
		close(publicKeyStarted)
		<-releaseMetadata
		return nil, nil
	}

	runDone := runAsync(func() error {
		return runWithOps(context.Background(), cfg, ops)
	})

	waitForSignal(t, identityStarted, "instance identity fetch")
	assertNotSignaled(t, userDataStarted, "userdata fetch before identity")
	assertNotSignaled(t, publicKeyStarted, "public key fetch before identity")

	close(releaseIdentity)
	waitForSignal(t, userDataStarted, "userdata fetch")
	waitForSignal(t, publicKeyStarted, "public key fetch")

	close(releaseMetadata)
	if err := <-runDone; err != nil {
		t.Fatalf("runWithOps returned error: %v", err)
	}
}

func TestRunStartsMetadataFetchesBeforeOptionalIdentityMetadataCompletes(t *testing.T) {
	cfg := testConfig(t.TempDir())
	ops := testLauncherOps()

	enrichmentStarted := make(chan struct{})
	releaseEnrichment := make(chan struct{})
	userDataStarted := make(chan struct{})
	publicKeyStarted := make(chan struct{})

	ops.enrichInstanceIdentity = func(_ context.Context, _ config, identity instanceIdentity) (instanceIdentity, error) {
		close(enrichmentStarted)
		<-releaseEnrichment
		return identity, nil
	}
	ops.fetchUserData = func(context.Context, config) ([]byte, error) {
		close(userDataStarted)
		return nil, nil
	}
	ops.fetchTemporaryPublicKey = func(context.Context, config) ([]byte, error) {
		close(publicKeyStarted)
		return nil, nil
	}

	runDone := runAsync(func() error {
		return runWithOps(context.Background(), cfg, ops)
	})

	waitForSignal(t, enrichmentStarted, "optional instance metadata enrichment")
	waitForSignal(t, userDataStarted, "userdata fetch")
	waitForSignal(t, publicKeyStarted, "public key fetch")

	close(releaseEnrichment)
	if err := <-runDone; err != nil {
		t.Fatalf("runWithOps returned error: %v", err)
	}
}

func TestRunCancelsMetadataFetchesWhenMarkerAlreadyMatches(t *testing.T) {
	cfg := testConfig(t.TempDir())
	ops := testLauncherOps()

	unexpectedCalls := make(chan string, 4)

	ops.waitForInstanceIdentity = func(context.Context, config) (instanceIdentity, error) {
		return instanceIdentity{InstanceID: "i-123", Region: "eu-west-3"}, nil
	}
	ops.fetchUserData = func(context.Context, config) ([]byte, error) {
		unexpectedCalls <- "userdata"
		return nil, nil
	}
	ops.fetchTemporaryPublicKey = func(context.Context, config) ([]byte, error) {
		unexpectedCalls <- "public-key"
		return nil, nil
	}
	ops.prefetchMatchingBootstrap = func(context.Context, config, string, []byte) (bool, error) {
		unexpectedCalls <- "prefetch"
		return false, nil
	}
	ops.markerMatchesInstance = func(string, string) (bool, error) {
		return true, nil
	}
	ops.installAuthorizedKey = func([]byte) error {
		unexpectedCalls <- "key"
		return nil
	}
	ops.prepareUserData = func(string, []byte) error {
		unexpectedCalls <- "prepare"
		return nil
	}
	ops.executeUserData = func(context.Context, config) error {
		unexpectedCalls <- "execute"
		return nil
	}
	ops.markDone = func(string, string) error {
		unexpectedCalls <- "mark"
		return nil
	}

	if err := runWithOps(context.Background(), cfg, ops); err != nil {
		t.Fatalf("runWithOps returned error: %v", err)
	}

	assertNoUnexpectedCall(t, unexpectedCalls)
}

func TestRunExecutesUserDataOnlyAfterApplyPhaseCompletes(t *testing.T) {
	cfg := testConfig(t.TempDir())
	ops := testLauncherOps()

	keyCalled := make(chan struct{})
	prepareCalled := make(chan struct{})
	executeStarted := make(chan struct{})
	keyRelease := make(chan struct{})
	prepareRelease := make(chan struct{})
	prefetchCalled := make(chan struct{})
	prefetchRelease := make(chan struct{})
	configPrefetchCalled := make(chan struct{})
	configPrefetchRelease := make(chan struct{})

	ops.waitForInstanceIdentity = func(context.Context, config) (instanceIdentity, error) {
		return instanceIdentity{InstanceID: "i-123", Region: "eu-west-3"}, nil
	}
	ops.fetchUserData = func(context.Context, config) ([]byte, error) {
		return []byte("#!/bin/sh\necho ok\n"), nil
	}
	ops.fetchTemporaryPublicKey = func(context.Context, config) ([]byte, error) {
		return []byte("ssh-ed25519 AAAA"), nil
	}
	ops.prefetchMatchingBootstrap = func(context.Context, config, string, []byte) (bool, error) {
		close(prefetchCalled)
		<-prefetchRelease
		return true, nil
	}
	ops.prefetchAgentConfigFiles = func(context.Context, config, instanceIdentity, []byte) error {
		close(configPrefetchCalled)
		<-configPrefetchRelease
		return nil
	}
	ops.installAuthorizedKey = func([]byte) error {
		close(keyCalled)
		<-keyRelease
		return nil
	}
	ops.prepareUserData = func(string, []byte) error {
		close(prepareCalled)
		<-prepareRelease
		return nil
	}
	ops.executeUserData = func(context.Context, config) error {
		close(executeStarted)
		return nil
	}

	runDone := runAsync(func() error {
		return runWithOps(context.Background(), cfg, ops)
	})

	waitForSignal(t, keyCalled, "authorized key install")
	waitForSignal(t, prepareCalled, "userdata preparation")
	waitForSignal(t, prefetchCalled, "bootstrap prefetch")
	waitForSignal(t, configPrefetchCalled, "agent config prefetch")
	assertNotSignaled(t, executeStarted, "userdata execution before apply completion")

	close(keyRelease)
	assertNotSignaled(t, executeStarted, "userdata execution after key completion")

	close(prepareRelease)
	assertNotSignaled(t, executeStarted, "userdata execution before prefetch completion")

	close(prefetchRelease)
	waitForSignal(t, executeStarted, "userdata execution")
	select {
	case err := <-runDone:
		t.Fatalf("runWithOps returned early: %v", err)
	case <-time.After(100 * time.Millisecond):
	}

	close(configPrefetchRelease)

	if err := <-runDone; err != nil {
		t.Fatalf("runWithOps returned error: %v", err)
	}
}

func TestRunFullModeExecutesUserDataWithoutReadinessDeadline(t *testing.T) {
	cfg := testConfig(t.TempDir())
	cfg.mode = launchModeFull
	ops := testLauncherOps()
	ops.fetchUserData = func(context.Context, config) ([]byte, error) {
		return []byte("#!/bin/sh\necho ok\n"), nil
	}
	ops.executeUserData = func(ctx context.Context, _ config) error {
		if deadline, ok := ctx.Deadline(); ok {
			return fmt.Errorf("unexpected userdata deadline: %s", deadline)
		}
		if err := ctx.Err(); err != nil {
			return fmt.Errorf("unexpected userdata context error: %w", err)
		}
		return nil
	}

	readinessCtx, cancel := context.WithTimeout(context.Background(), time.Nanosecond)
	defer cancel()
	<-readinessCtx.Done()

	if err := runWithOps(readinessCtx, cfg, ops); err != nil {
		t.Fatalf("runWithOps returned error: %v", err)
	}
}

func TestRunMinimalModeExecutesUserDataWithReadinessDeadline(t *testing.T) {
	cfg := testConfig(t.TempDir())
	ops := testLauncherOps()
	ops.fetchUserData = func(context.Context, config) ([]byte, error) {
		return []byte("#!/bin/sh\necho ok\n"), nil
	}
	ops.executeUserData = func(ctx context.Context, _ config) error {
		if _, ok := ctx.Deadline(); !ok {
			return fmt.Errorf("expected userdata readiness deadline")
		}
		return nil
	}

	readinessCtx, cancel := context.WithTimeout(context.Background(), time.Hour)
	defer cancel()
	if err := runWithOps(readinessCtx, cfg, ops); err != nil {
		t.Fatalf("runWithOps returned error: %v", err)
	}
}

func TestRunMinimalModeReportsReadinessCancellationFromUserData(t *testing.T) {
	cfg := testConfig(t.TempDir())
	ops := testLauncherOps()
	ops.fetchUserData = func(context.Context, config) ([]byte, error) {
		return []byte("#!/bin/sh\necho ok\n"), nil
	}

	readinessCtx, cancel := context.WithCancel(context.Background())
	ops.executeUserData = func(context.Context, config) error {
		cancel()
		return fmt.Errorf("script interrupted")
	}

	err := runWithOps(readinessCtx, cfg, ops)
	if err == nil || !strings.Contains(err.Error(), "executing userdata script: context canceled") {
		t.Fatalf("unexpected runWithOps error: %v", err)
	}
}

func TestRunTreatsRootResizeFailureAsWarning(t *testing.T) {
	cfg := testConfig(t.TempDir())
	ops := testLauncherOps()

	var logs bytes.Buffer
	originalWriter := log.Writer()
	originalFlags := log.Flags()
	log.SetOutput(&logs)
	log.SetFlags(0)
	defer func() {
		log.SetOutput(originalWriter)
		log.SetFlags(originalFlags)
	}()

	ops.startRootFilesystemResize = func(context.Context) <-chan rootResizeResult {
		done := make(chan rootResizeResult, 1)
		done <- rootResizeResult{err: fmt.Errorf("resize failed")}
		close(done)
		return done
	}

	if err := runWithOps(context.Background(), cfg, ops); err != nil {
		t.Fatalf("runWithOps returned error: %v", err)
	}
	if !strings.Contains(logs.String(), "warning: root filesystem resize skipped: resize failed") {
		t.Fatalf("expected root resize warning, got %q", logs.String())
	}
}

func TestRunBoundsRunnerPrefetchWait(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		cfg := testConfig(t.TempDir())
		ops := testLauncherOps()
		prefetchFinished := make(chan struct{})
		ops.prefetchRunner = func(ctx context.Context) (int64, error) {
			defer close(prefetchFinished)
			// A blocked file read cannot observe context cancellation.
			time.Sleep(runnerPrefetchTimeout + time.Second)
			return 0, ctx.Err()
		}

		started := time.Now()
		if err := runWithOps(context.Background(), cfg, ops); err != nil {
			t.Errorf("runWithOps returned error: %v", err)
		}
		elapsed := time.Since(started)
		// Let the simulated read finish before leaving the synctest bubble.
		<-prefetchFinished
		if elapsed != runnerPrefetchTimeout {
			t.Errorf("runner prefetch delayed exit by %s, want %s", elapsed, runnerPrefetchTimeout)
		}
		assertStepAbsent(t, mustLoadSteps(t, cfg.timingsPath), "rolaunch.runner-prefetched")
	})
}

func TestRunRecordsRunnerPrefetchCompletionTime(t *testing.T) {
	for _, userDataDuration := range []time.Duration{5 * time.Second, runnerPrefetchTimeout + 5*time.Second} {
		t.Run(userDataDuration.String(), func(t *testing.T) {
			var logs bytes.Buffer
			originalWriter := log.Writer()
			log.SetOutput(&logs)
			defer log.SetOutput(originalWriter)

			synctest.Test(t, func(t *testing.T) {
				cfg := testConfig(t.TempDir())
				cfg.mode = launchModeFull
				ops := testLauncherOps()
				userDataFinished := false
				var completedAt time.Time
				ops.prefetchRunner = func(context.Context) (int64, error) {
					if !userDataFinished {
						t.Error("runner prefetch started before userdata finished")
					}
					completedAt = time.Now()
					return 1 << 20, nil
				}
				ops.fetchUserData = func(context.Context, config) ([]byte, error) {
					return []byte("#!/bin/sh\ntrue\n"), nil
				}
				ops.executeUserData = func(context.Context, config) error {
					time.Sleep(userDataDuration)
					userDataFinished = true
					return nil
				}

				if err := runWithOps(context.Background(), cfg, ops); err != nil {
					t.Fatalf("runWithOps returned error: %v", err)
				}
				steps := mustLoadSteps(t, cfg.timingsPath)
				assertStepsPresent(t, steps, []string{"rolaunch.userdata-finished", "rolaunch.done", "rolaunch.runner-prefetched"})
				assertStepBefore(t, steps, "rolaunch.userdata-finished", "rolaunch.done")
				assertStepBefore(t, steps, "rolaunch.done", "rolaunch.runner-prefetched")
				for _, step := range steps {
					if step.Name == "rolaunch.runner-prefetched" && !step.Time.Equal(completedAt) {
						t.Errorf("runner prefetch milestone is %s late", step.Time.Sub(completedAt))
					}
				}
				if !strings.Contains(logs.String(), "prefetched 1 MiB of runner files in 0s") {
					t.Errorf("expected actual prefetch duration in logs, got: %s", logs.String())
				}
				if strings.Contains(logs.String(), "warning:") {
					t.Errorf("completed runner prefetch produced a warning: %s", logs.String())
				}
			})
		})
	}
}

func TestRunPrefetchesRunnerFilesWhenMarkerAlreadyMatches(t *testing.T) {
	t.Parallel()

	cfg := testConfig(t.TempDir())
	ops := testLauncherOps()
	prefetched := make(chan struct{})
	ops.markerMatchesInstance = func(string, string) (bool, error) {
		return true, nil
	}
	ops.prefetchRunner = func(context.Context) (int64, error) {
		close(prefetched)
		return 1 << 20, nil
	}

	if err := runWithOps(context.Background(), cfg, ops); err != nil {
		t.Fatalf("runWithOps returned error: %v", err)
	}
	waitForSignal(t, prefetched, "runner prefetch on stop/start boot")
	steps := mustLoadSteps(t, cfg.timingsPath)
	assertStepsPresent(t, steps, []string{"rolaunch.userdata-skipped", "rolaunch.done", "rolaunch.runner-prefetched"})
	assertStepBefore(t, steps, "rolaunch.done", "rolaunch.runner-prefetched")
}

func TestTimingRecorderSaveWritesNewFile(t *testing.T) {
	t.Parallel()

	path := filepath.Join(t.TempDir(), "timings.json")
	recorder := newTimingRecorder()
	recorder.add("rolaunch.started", time.Date(2026, 3, 31, 10, 0, 0, 0, time.UTC))
	recorder.add("rolaunch.done", time.Date(2026, 3, 31, 10, 0, 2, 0, time.UTC))

	if err := recorder.save(path); err != nil {
		t.Fatalf("save returned error: %v", err)
	}

	steps, err := loadTimingSteps(path)
	if err != nil {
		t.Fatalf("loadTimingSteps returned error: %v", err)
	}
	assertStepNames(t, steps, []string{
		"rolaunch.started",
		"rolaunch.done",
	})
}

func TestTimingRecorderSaveMergesExistingAndSorts(t *testing.T) {
	t.Parallel()

	path := filepath.Join(t.TempDir(), "timings.json")
	existing := []Step{
		{Name: "agent-booting", Time: time.Date(2026, 3, 31, 10, 0, 3, 0, time.UTC)},
		{Name: "runner-setup-user", Time: time.Date(2026, 3, 31, 10, 0, 5, 0, time.UTC)},
	}
	raw, err := json.Marshal(existing)
	if err != nil {
		t.Fatalf("marshal existing steps: %v", err)
	}
	if err := os.WriteFile(path, raw, 0o644); err != nil {
		t.Fatalf("write existing timings: %v", err)
	}

	recorder := newTimingRecorder()
	recorder.add("rolaunch.started", time.Date(2026, 3, 31, 10, 0, 1, 0, time.UTC))
	recorder.add("rolaunch.done", time.Date(2026, 3, 31, 10, 0, 4, 0, time.UTC))

	if err := recorder.save(path); err != nil {
		t.Fatalf("save returned error: %v", err)
	}

	steps, err := loadTimingSteps(path)
	if err != nil {
		t.Fatalf("loadTimingSteps returned error: %v", err)
	}
	assertStepNames(t, steps, []string{
		"rolaunch.started",
		"agent-booting",
		"rolaunch.done",
		"runner-setup-user",
	})
}

func TestTimingRecorderSaveTreatsEmptyExistingFileAsNoData(t *testing.T) {
	t.Parallel()

	path := filepath.Join(t.TempDir(), "timings.json")
	if err := os.WriteFile(path, nil, 0o644); err != nil {
		t.Fatalf("write empty timings file: %v", err)
	}

	recorder := newTimingRecorder()
	recorder.add("rolaunch.started", time.Date(2026, 3, 31, 10, 0, 1, 0, time.UTC))
	recorder.add("rolaunch.done", time.Date(2026, 3, 31, 10, 0, 4, 0, time.UTC))

	if err := recorder.save(path); err != nil {
		t.Fatalf("save returned error: %v", err)
	}

	steps, err := loadTimingSteps(path)
	if err != nil {
		t.Fatalf("loadTimingSteps returned error: %v", err)
	}
	assertStepNames(t, steps, []string{
		"rolaunch.started",
		"rolaunch.done",
	})
}

func TestTimingRecorderSaveDedupesExistingAndCurrentSteps(t *testing.T) {
	t.Parallel()

	path := filepath.Join(t.TempDir(), "timings.json")
	startedAt := time.Date(2026, 3, 31, 10, 0, 1, 0, time.UTC)
	existing := []Step{
		{Name: "rolaunch.started", Time: startedAt},
	}
	raw, err := json.Marshal(existing)
	if err != nil {
		t.Fatalf("marshal existing steps: %v", err)
	}
	if err := os.WriteFile(path, raw, 0o644); err != nil {
		t.Fatalf("write existing timings: %v", err)
	}

	recorder := newTimingRecorder()
	recorder.add("rolaunch.started", startedAt)
	recorder.add("rolaunch.done", time.Date(2026, 3, 31, 10, 0, 4, 0, time.UTC))

	if err := recorder.save(path); err != nil {
		t.Fatalf("save returned error: %v", err)
	}

	steps, err := loadTimingSteps(path)
	if err != nil {
		t.Fatalf("loadTimingSteps returned error: %v", err)
	}
	assertStepNames(t, steps, []string{
		"rolaunch.started",
		"rolaunch.done",
	})
}

func TestTimingRecorderSaveReturnsErrorForUnreadablePath(t *testing.T) {
	t.Parallel()

	path := filepath.Join(t.TempDir(), "timings.json")
	if err := os.Mkdir(path, 0o755); err != nil {
		t.Fatalf("mkdir timings path: %v", err)
	}

	recorder := newTimingRecorder()
	recorder.add("rolaunch.started", time.Date(2026, 3, 31, 10, 0, 0, 0, time.UTC))

	if err := recorder.save(path); err == nil {
		t.Fatal("expected save to fail for unreadable timings path")
	}
}

func TestRunPersistsTimingsForNormalUserDataExecution(t *testing.T) {
	t.Parallel()

	cfg := testConfig(t.TempDir())
	ops := testLauncherOps()
	ops.fetchUserData = func(context.Context, config) ([]byte, error) {
		return []byte("#!/bin/sh\necho ok\n"), nil
	}
	ops.fetchTemporaryPublicKey = func(context.Context, config) ([]byte, error) {
		return []byte("ssh-ed25519 AAAA"), nil
	}

	if err := runWithOps(context.Background(), cfg, ops); err != nil {
		t.Fatalf("runWithOps returned error: %v", err)
	}

	steps := mustLoadSteps(t, cfg.timingsPath)
	assertStepSequenceStartsWith(t, steps, "rolaunch.started")
	assertStepSequenceEndsWith(t, steps, "rolaunch.done")
	assertStepsPresent(t, steps, []string{
		"rolaunch.started",
		"rolaunch.imds-ready",
		"rolaunch.host-key-ready",
		"rolaunch.identity-ready",
		"rolaunch.bootstrap-ready",
		"rolaunch.userdata-started",
		"rolaunch.userdata-finished",
		"rolaunch.done",
	})
	assertStepAbsent(t, steps, "rolaunch.userdata-skipped")
	assertStepAbsent(t, steps, "rolaunch.root-resize-finished")
}

func TestRunPersistsTimingsForPrefetchedBootstrap(t *testing.T) {
	t.Parallel()

	cfg := testConfig(t.TempDir())
	ops := testLauncherOps()
	ops.fetchUserData = func(context.Context, config) ([]byte, error) {
		return []byte("#!/bin/sh\necho ok\n"), nil
	}
	ops.prefetchMatchingBootstrap = func(context.Context, config, string, []byte) (bool, error) {
		return true, nil
	}

	if err := runWithOps(context.Background(), cfg, ops); err != nil {
		t.Fatalf("runWithOps returned error: %v", err)
	}

	steps := mustLoadSteps(t, cfg.timingsPath)
	assertStepsPresent(t, steps, []string{
		"rolaunch.agent-prefetched",
		"rolaunch.bootstrap-ready",
	})
}

func TestRunExecutesUserDataWhenAgentPrefetchFails(t *testing.T) {
	var logs bytes.Buffer
	originalWriter := log.Writer()
	originalFlags := log.Flags()
	log.SetOutput(&logs)
	log.SetFlags(0)
	defer func() {
		log.SetOutput(originalWriter)
		log.SetFlags(originalFlags)
	}()

	for _, mode := range []launchMode{launchModeMinimal, launchModeFull} {
		t.Run(string(mode), func(t *testing.T) {
			cfg := testConfig(t.TempDir())
			cfg.mode = mode
			ops := testLauncherOps()
			executed := make(chan struct{})
			markedDone := make(chan struct{})
			ops.fetchUserData = func(context.Context, config) ([]byte, error) {
				return []byte("#!/bin/sh\necho ok\n"), nil
			}
			ops.prefetchMatchingBootstrap = func(context.Context, config, string, []byte) (bool, error) {
				return true, fmt.Errorf("download s3://bucket/agents/agent-linux-x86_64: lookup bucket.s3.us-east-1.amazonaws.com on 127.0.0.53:53: server misbehaving")
			}
			ops.executeUserData = func(context.Context, config) error {
				close(executed)
				return nil
			}
			ops.markDone = func(string, string) error {
				close(markedDone)
				return nil
			}

			if err := runWithOps(context.Background(), cfg, ops); err != nil {
				t.Fatalf("runWithOps returned error: %v", err)
			}
			waitForSignal(t, executed, "userdata execution")
			waitForSignal(t, markedDone, "done marker")

			steps := mustLoadSteps(t, cfg.timingsPath)
			assertStepsPresent(t, steps, []string{
				"rolaunch.bootstrap-ready",
				"rolaunch.userdata-started",
				"rolaunch.userdata-finished",
				"rolaunch.done",
			})
			assertStepAbsent(t, steps, "rolaunch.agent-prefetched")
		})
	}

	if !strings.Contains(logs.String(), "warning: failed to prefetch RunsOn agent, userdata will download it: download s3://bucket/agents/agent-linux-x86_64") {
		t.Fatalf("expected prefetch warning, got %q", logs.String())
	}
}

func TestRunPersistsStartedTimingImmediately(t *testing.T) {
	t.Parallel()

	cfg := testConfig(t.TempDir())
	ops := testLauncherOps()
	releaseIdentity := make(chan struct{})
	ops.waitForInstanceIdentity = func(context.Context, config) (instanceIdentity, error) {
		<-releaseIdentity
		return instanceIdentity{InstanceID: "i-123", Region: "eu-west-3"}, nil
	}

	runDone := runAsync(func() error {
		return runWithOps(context.Background(), cfg, ops)
	})

	var steps []Step
	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		if _, err := os.Stat(cfg.timingsPath); err == nil {
			steps = mustLoadSteps(t, cfg.timingsPath)
			break
		}
		time.Sleep(10 * time.Millisecond)
	}
	if len(steps) == 0 {
		t.Fatal("expected timings file to be created before run completion")
	}
	assertStepNames(t, steps, []string{"rolaunch.started"})

	close(releaseIdentity)
	if err := <-runDone; err != nil {
		t.Fatalf("runWithOps returned error: %v", err)
	}
}

func TestRunPersistsTimingsWhenMarkerAlreadyMatches(t *testing.T) {
	t.Parallel()

	cfg := testConfig(t.TempDir())
	ops := testLauncherOps()
	ops.markerMatchesInstance = func(string, string) (bool, error) {
		return true, nil
	}

	if err := runWithOps(context.Background(), cfg, ops); err != nil {
		t.Fatalf("runWithOps returned error: %v", err)
	}

	steps := mustLoadSteps(t, cfg.timingsPath)
	assertStepSequenceStartsWith(t, steps, "rolaunch.started")
	assertStepSequenceEndsWith(t, steps, "rolaunch.done")
	assertStepsPresent(t, steps, []string{
		"rolaunch.started",
		"rolaunch.imds-ready",
		"rolaunch.host-key-ready",
		"rolaunch.identity-ready",
		"rolaunch.userdata-skipped",
		"rolaunch.done",
	})
	assertStepAbsent(t, steps, "rolaunch.bootstrap-ready")
}

func TestRunPersistsTimingsForEmptyUserData(t *testing.T) {
	t.Parallel()

	cfg := testConfig(t.TempDir())
	ops := testLauncherOps()

	if err := runWithOps(context.Background(), cfg, ops); err != nil {
		t.Fatalf("runWithOps returned error: %v", err)
	}

	steps := mustLoadSteps(t, cfg.timingsPath)
	assertStepSequenceStartsWith(t, steps, "rolaunch.started")
	assertStepSequenceEndsWith(t, steps, "rolaunch.done")
	assertStepsPresent(t, steps, []string{
		"rolaunch.started",
		"rolaunch.imds-ready",
		"rolaunch.host-key-ready",
		"rolaunch.identity-ready",
		"rolaunch.bootstrap-ready",
		"rolaunch.userdata-skipped",
		"rolaunch.done",
	})
	assertStepAbsent(t, steps, "rolaunch.userdata-started")
	assertStepAbsent(t, steps, "rolaunch.userdata-finished")
}

func TestRunFullModeWaitsForRootResizeBeforeExecutingUserDataAndPersistsMilestone(t *testing.T) {
	t.Parallel()

	cfg := testConfig(t.TempDir())
	cfg.mode = launchModeFull
	ops := testLauncherOps()
	ops.fetchUserData = func(context.Context, config) ([]byte, error) {
		return []byte("#!/bin/sh\necho ok\n"), nil
	}

	resizeDone := make(chan rootResizeResult, 1)
	resizeWaitStarted := make(chan struct{})
	executeStarted := make(chan struct{})
	allowExecuteFinish := make(chan struct{})

	ops.startRootFilesystemResize = func(context.Context) <-chan rootResizeResult {
		return resizeDone
	}
	ops.waitForRootFilesystemResize = func(done <-chan rootResizeResult) bool {
		close(resizeWaitStarted)
		return waitForRootFilesystemResize(done)
	}
	ops.executeUserData = func(context.Context, config) error {
		close(executeStarted)
		<-allowExecuteFinish
		return nil
	}

	runDone := runAsync(func() error {
		return runWithOps(context.Background(), cfg, ops)
	})

	waitForSignal(t, resizeWaitStarted, "root resize wait")
	assertNotSignaled(t, executeStarted, "userdata execution before root resize completion")

	resizeDone <- rootResizeResult{changed: true}
	close(resizeDone)
	waitForSignal(t, executeStarted, "userdata execution")
	close(allowExecuteFinish)

	if err := <-runDone; err != nil {
		t.Fatalf("runWithOps returned error: %v", err)
	}

	steps := mustLoadSteps(t, cfg.timingsPath)
	assertStepSequenceStartsWith(t, steps, "rolaunch.started")
	assertStepSequenceEndsWith(t, steps, "rolaunch.done")
	assertStepsPresent(t, steps, []string{
		"rolaunch.started",
		"rolaunch.imds-ready",
		"rolaunch.host-key-ready",
		"rolaunch.identity-ready",
		"rolaunch.bootstrap-ready",
		"rolaunch.root-resize-finished",
		"rolaunch.userdata-started",
		"rolaunch.userdata-finished",
		"rolaunch.done",
	})
	assertStepBefore(t, steps, "rolaunch.root-resize-finished", "rolaunch.userdata-started")
}

func TestRunMinimalModeWaitsForRootResizeAfterUserDataAndPersistsMilestone(t *testing.T) {
	t.Parallel()

	cfg := testConfig(t.TempDir())
	ops := testLauncherOps()
	ops.fetchUserData = func(context.Context, config) ([]byte, error) {
		return []byte("#!/bin/sh\necho ok\n"), nil
	}

	resizeDone := make(chan rootResizeResult, 1)
	resizeWaitStarted := make(chan struct{})
	executeStarted := make(chan struct{})
	allowExecuteFinish := make(chan struct{})

	ops.startRootFilesystemResize = func(context.Context) <-chan rootResizeResult {
		return resizeDone
	}
	ops.waitForRootFilesystemResize = func(done <-chan rootResizeResult) bool {
		close(resizeWaitStarted)
		return waitForRootFilesystemResize(done)
	}
	ops.executeUserData = func(context.Context, config) error {
		close(executeStarted)
		<-allowExecuteFinish
		return nil
	}

	runDone := runAsync(func() error {
		return runWithOps(context.Background(), cfg, ops)
	})

	waitForSignal(t, executeStarted, "userdata execution")
	assertNotSignaled(t, resizeWaitStarted, "root resize wait before userdata completion")
	close(allowExecuteFinish)
	waitForSignal(t, resizeWaitStarted, "root resize wait")
	select {
	case err := <-runDone:
		t.Fatalf("runWithOps returned before root resize completion: %v", err)
	default:
	}

	resizeDone <- rootResizeResult{changed: true}
	close(resizeDone)
	if err := <-runDone; err != nil {
		t.Fatalf("runWithOps returned error: %v", err)
	}

	steps := mustLoadSteps(t, cfg.timingsPath)
	assertStepsPresent(t, steps, []string{
		"rolaunch.userdata-started",
		"rolaunch.userdata-finished",
		"rolaunch.root-resize-finished",
		"rolaunch.done",
	})
	assertStepBefore(t, steps, "rolaunch.userdata-finished", "rolaunch.root-resize-finished")
}

func TestRunIgnoresInvalidExistingTimingsFile(t *testing.T) {
	t.Parallel()

	cfg := testConfig(t.TempDir())
	if err := os.WriteFile(cfg.timingsPath, []byte("{"), 0o644); err != nil {
		t.Fatalf("write invalid timings file: %v", err)
	}

	var logs bytes.Buffer
	originalWriter := log.Writer()
	originalFlags := log.Flags()
	log.SetOutput(&logs)
	log.SetFlags(0)
	defer func() {
		log.SetOutput(originalWriter)
		log.SetFlags(originalFlags)
	}()

	if err := runWithOps(context.Background(), cfg, testLauncherOps()); err != nil {
		t.Fatalf("runWithOps returned error: %v", err)
	}
	if !strings.Contains(logs.String(), "warning: failed to save timing milestones") {
		t.Fatalf("expected timings warning, got %q", logs.String())
	}
}

func TestRunPersistsInstanceIdentity(t *testing.T) {
	t.Parallel()

	cfg := testConfig(t.TempDir())
	ops := testLauncherOps()
	publicIP := "54.0.0.1"
	instanceLifecycle := "spot"
	ops.waitForInstanceIdentity = func(context.Context, config) (instanceIdentity, error) {
		return instanceIdentity{
			InstanceID:       "i-123",
			Region:           "eu-west-3",
			AvailabilityZone: "eu-west-3a",
			PrivateIP:        "10.0.0.10",
			InstanceType:     "c7i.large",
			ImageID:          "ami-123",
			Architecture:     "x86_64",
		}, nil
	}
	ops.enrichInstanceIdentity = func(_ context.Context, _ config, identity instanceIdentity) (instanceIdentity, error) {
		identity.PublicIPv4 = &publicIP
		identity.InstanceLifecycle = &instanceLifecycle
		return identity, nil
	}

	if err := runWithOps(context.Background(), cfg, ops); err != nil {
		t.Fatalf("runWithOps returned error: %v", err)
	}

	identity, err := loadInstanceIdentity(cfg.identityPath)
	if err != nil {
		t.Fatalf("loadInstanceIdentity returned error: %v", err)
	}
	if identity.InstanceID != "i-123" {
		t.Fatalf("unexpected instance id %q", identity.InstanceID)
	}
	if identity.Region != "eu-west-3" {
		t.Fatalf("unexpected region %q", identity.Region)
	}
	if identity.PublicIPv4 == nil || *identity.PublicIPv4 != publicIP {
		t.Fatalf("unexpected public ip %#v", identity.PublicIPv4)
	}
	if identity.InstanceLifecycle == nil || *identity.InstanceLifecycle != instanceLifecycle {
		t.Fatalf("unexpected instance lifecycle %#v", identity.InstanceLifecycle)
	}
}

func TestRunPersistsInstanceIdentityWhenUserdataAlreadyProcessed(t *testing.T) {
	t.Parallel()

	cfg := testConfig(t.TempDir())
	ops := testLauncherOps()
	ops.markerMatchesInstance = func(string, string) (bool, error) {
		return true, nil
	}

	if err := runWithOps(context.Background(), cfg, ops); err != nil {
		t.Fatalf("runWithOps returned error: %v", err)
	}

	identity, err := loadInstanceIdentity(cfg.identityPath)
	if err != nil {
		t.Fatalf("loadInstanceIdentity returned error: %v", err)
	}
	if identity.InstanceID != "i-123" {
		t.Fatalf("unexpected instance id %q", identity.InstanceID)
	}
}

func TestMarkerMatchesInstance(t *testing.T) {
	t.Parallel()

	path := filepath.Join(t.TempDir(), "done-marker")
	if err := os.WriteFile(path, []byte("i-abc123\n"), 0o600); err != nil {
		t.Fatalf("write marker: %v", err)
	}

	matched, err := markerMatchesInstance(path, "i-abc123")
	if err != nil {
		t.Fatalf("markerMatchesInstance returned error: %v", err)
	}
	if !matched {
		t.Fatal("expected marker to match current instance")
	}

	matched, err = markerMatchesInstance(path, "i-def456")
	if err != nil {
		t.Fatalf("markerMatchesInstance returned error for non-match: %v", err)
	}
	if matched {
		t.Fatal("expected marker not to match different instance")
	}
}

func TestMarkerMatchesInstanceIgnoresLegacyDoneMarker(t *testing.T) {
	t.Parallel()

	path := filepath.Join(t.TempDir(), "done-marker")
	if err := os.WriteFile(path, []byte("done"), 0o600); err != nil {
		t.Fatalf("write legacy marker: %v", err)
	}

	matched, err := markerMatchesInstance(path, "i-abc123")
	if err != nil {
		t.Fatalf("markerMatchesInstance returned error: %v", err)
	}
	if matched {
		t.Fatal("expected legacy marker to be ignored")
	}
}

func TestMarkDoneWritesInstanceID(t *testing.T) {
	t.Parallel()

	path := filepath.Join(t.TempDir(), "done-marker")
	if err := markDone(path, "i-abc123"); err != nil {
		t.Fatalf("markDone returned error: %v", err)
	}

	raw, err := os.ReadFile(path)
	if err != nil {
		t.Fatalf("read marker: %v", err)
	}
	if got := string(raw); got != "i-abc123\n" {
		t.Fatalf("unexpected marker contents %q", got)
	}
}

func TestExt4FilesystemSizeReadsSuperblock(t *testing.T) {
	t.Parallel()

	img := filepath.Join(t.TempDir(), "root.img")
	buf := make([]byte, 2048)
	sb := buf[1024:]
	// 7601915 blocks * 4096 bytes (s_log_block_size=2) = 31137443840 bytes
	const blocks uint32 = 7601915
	binary.LittleEndian.PutUint32(sb[0x04:0x08], blocks)
	binary.LittleEndian.PutUint32(sb[0x18:0x1c], 2) // 4096-byte blocks
	binary.LittleEndian.PutUint16(sb[0x38:0x3a], 0xEF53)
	if err := os.WriteFile(img, buf, 0o600); err != nil {
		t.Fatal(err)
	}

	got, err := ext4FilesystemSize(img)
	if err != nil {
		t.Fatalf("ext4FilesystemSize returned error: %v", err)
	}
	const want int64 = int64(blocks) * 4096
	if got != want {
		t.Fatalf("ext4FilesystemSize = %d, want %d", got, want)
	}
}

func TestRootMountInfoFromMountInfoResolvesDevRoot(t *testing.T) {
	t.Parallel()

	dir := t.TempDir()
	mountInfo := filepath.Join(dir, "mountinfo")
	sysDevBlock := filepath.Join(dir, "sys-dev-block")
	if err := os.MkdirAll(sysDevBlock, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink("../../devices/pci0000:00/nvme0n1/nvme0n1p1", filepath.Join(sysDevBlock, "259:1")); err != nil {
		t.Fatal(err)
	}
	content := "29 1 259:1 / / rw,relatime shared:1 - ext4 /dev/root rw,discard\n"
	if err := os.WriteFile(mountInfo, []byte(content), 0o644); err != nil {
		t.Fatal(err)
	}

	source, fsType, err := rootMountInfoFromMountInfo(mountInfo, sysDevBlock)
	if err != nil {
		t.Fatalf("rootMountInfoFromMountInfo returned error: %v", err)
	}
	if source != "/dev/nvme0n1p1" || fsType != "ext4" {
		t.Fatalf("got (%q, %q), want (/dev/nvme0n1p1, ext4)", source, fsType)
	}
}

func testConfig(workDir string) config {
	return config{
		identityPath: filepath.Join(workDir, "instance-identity.json"),
		workDir:      workDir,
		userDataPath: filepath.Join(workDir, defaultUserDataName),
		doneMarker:   filepath.Join(workDir, defaultDoneMarkerName),
		timingsPath:  filepath.Join(workDir, "timings.json"),
		mode:         launchModeMinimal,
	}
}

func testLauncherOps() launcherOps {
	return launcherOps{
		ensureHostKey:        func() error { return nil },
		prefetchRunner:       func(context.Context) (int64, error) { return 0, nil },
		makeWorkDir:          func(string) error { return nil },
		ensureResolverConfig: func(string) error { return nil },
		waitForInstanceIdentity: func(context.Context, config) (instanceIdentity, error) {
			return instanceIdentity{InstanceID: "i-123", Region: "eu-west-3"}, nil
		},
		configureInstanceHostname: func(instanceIdentity) error { return nil },
		enrichInstanceIdentity: func(_ context.Context, _ config, identity instanceIdentity) (instanceIdentity, error) {
			return identity, nil
		},
		fetchUserData: func(context.Context, config) ([]byte, error) {
			return nil, nil
		},
		fetchTemporaryPublicKey: func(context.Context, config) ([]byte, error) {
			return nil, nil
		},
		prefetchMatchingBootstrap: func(context.Context, config, string, []byte) (bool, error) {
			return false, nil
		},
		prefetchAgentConfigFiles: func(context.Context, config, instanceIdentity, []byte) error {
			return nil
		},
		markerMatchesInstance: func(string, string) (bool, error) {
			return false, nil
		},
		installAuthorizedKey: func([]byte) error { return nil },
		prepareUserData:      func(string, []byte) error { return nil },
		executeUserData:      func(context.Context, config) error { return nil },
		markDone:             func(string, string) error { return nil },
		startRootFilesystemResize: func(context.Context) <-chan rootResizeResult {
			return rootResizeDoneResult(rootResizeResult{})
		},
		waitForRootFilesystemResize: waitForRootFilesystemResize,
	}
}

func rootResizeDoneResult(result rootResizeResult) <-chan rootResizeResult {
	done := make(chan rootResizeResult, 1)
	done <- result
	close(done)
	return done
}

func runAsync(fn func() error) <-chan error {
	done := make(chan error, 1)
	go func() {
		done <- fn()
		close(done)
	}()
	return done
}

func waitForSignal(t *testing.T, ch <-chan struct{}, name string) {
	t.Helper()

	select {
	case <-ch:
	case <-time.After(2 * time.Second):
		t.Fatalf("timed out waiting for %s", name)
	}
}

func assertNotSignaled(t *testing.T, ch <-chan struct{}, name string) {
	t.Helper()

	select {
	case <-ch:
		t.Fatalf("unexpected %s", name)
	default:
	}
}

func assertNoUnexpectedCall(t *testing.T, ch <-chan string) {
	t.Helper()

	select {
	case call := <-ch:
		t.Fatalf("unexpected call to %s", call)
	default:
	}
}

func mustLoadSteps(t *testing.T, path string) []Step {
	t.Helper()

	steps, err := loadTimingSteps(path)
	if err != nil {
		t.Fatalf("loadTimingSteps returned error: %v", err)
	}
	return steps
}

func assertStepNames(t *testing.T, steps []Step, want []string) {
	t.Helper()

	got := make([]string, 0, len(steps))
	for _, step := range steps {
		got = append(got, step.Name)
	}

	if len(got) != len(want) {
		t.Fatalf("unexpected step count: got %v want %v", got, want)
	}
	for i := range want {
		if got[i] != want[i] {
			t.Fatalf("unexpected steps: got %v want %v", got, want)
		}
	}
}

func assertStepsPresent(t *testing.T, steps []Step, want []string) {
	t.Helper()

	for _, name := range want {
		found := false
		for _, step := range steps {
			if step.Name == name {
				found = true
				break
			}
		}
		if !found {
			t.Fatalf("missing step %q in %+v", name, steps)
		}
	}
}

func assertStepSequenceStartsWith(t *testing.T, steps []Step, name string) {
	t.Helper()

	if len(steps) == 0 || steps[0].Name != name {
		t.Fatalf("unexpected first step: got %+v want %q first", steps, name)
	}
}

func assertStepSequenceEndsWith(t *testing.T, steps []Step, name string) {
	t.Helper()

	if len(steps) == 0 || steps[len(steps)-1].Name != name {
		t.Fatalf("unexpected last step: got %+v want %q last", steps, name)
	}
}

func assertStepAbsent(t *testing.T, steps []Step, name string) {
	t.Helper()

	for _, step := range steps {
		if step.Name == name {
			t.Fatalf("unexpected step %q in %+v", name, steps)
		}
	}
}

func assertStepBefore(t *testing.T, steps []Step, before string, after string) {
	t.Helper()

	positions := make(map[string]int, 2)
	for index, step := range steps {
		if step.Name == before || step.Name == after {
			positions[step.Name] = index
		}
	}
	beforeIndex, hasBefore := positions[before]
	afterIndex, hasAfter := positions[after]
	if !hasBefore || !hasAfter || beforeIndex >= afterIndex {
		t.Fatalf("expected %q before %q in %+v", before, after, steps)
	}
}
