package main

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"sync"
	"time"

	aws "github.com/aws/aws-sdk-go-v2/aws"
	"github.com/aws/aws-sdk-go-v2/aws/retry"
	awshttp "github.com/aws/aws-sdk-go-v2/aws/transport/http"
	awsconfig "github.com/aws/aws-sdk-go-v2/config"
	"github.com/aws/aws-sdk-go-v2/feature/ec2/imds"
	"github.com/aws/aws-sdk-go-v2/service/s3"
	smithyhttp "github.com/aws/smithy-go/transport/http"
)

const (
	imdsPublicKeysMetadataPath = "public-keys"
	imdsPublicKeySuffix        = "openssh-key"
	imdsLocalHostnamePath      = "local-hostname"
	runsOnInstanceConfigPath   = "/runs-on/instance-config.json"
	runsOnRunnerConfigPath     = "/runs-on/config.json"
	agentPrefetchRetryBudget   = 45 * time.Second
)

type retryBackoff struct {
	initial time.Duration
	max     time.Duration
}

var agentPrefetchBackoff = retryBackoff{initial: 250 * time.Millisecond, max: 2 * time.Second}

type s3ClientEntry struct {
	ready  chan struct{}
	client *s3.Client
	creds  aws.CredentialsProvider
	err    error
}

type awsState struct {
	mu             sync.Mutex
	metadataClient *imds.Client
	s3Entries      map[string]*s3ClientEntry
}

type bootstrapPrefetchSpec struct {
	BootstrapTag      string
	BootstrapPath     string
	AgentBinaryName   string
	S3Bucket          string
	S3Key             string
	DownloadedBinPath string
}

type bootstrapEnvValues struct {
	S3BucketCache string
	RoleID        string
}

type s3ObjectGetter interface {
	GetObject(context.Context, *s3.GetObjectInput, ...func(*s3.Options)) (*s3.GetObjectOutput, error)
}

func newAWSState() *awsState {
	return &awsState{
		s3Entries: make(map[string]*s3ClientEntry),
	}
}

func (s *awsState) waitForReadinessAndFetchIdentity(ctx context.Context, cfg config) (instanceIdentity, error) {
	ticker := time.NewTicker(defaultReadinessInterval)
	defer ticker.Stop()
	loggedWaiting := false
	watchdog := newNetworkWatchdog()

	for {
		if ctx.Err() != nil {
			return instanceIdentity{}, fmt.Errorf("timed out waiting for IMDSv2: %w", ctx.Err())
		}

		identity, err := s.fetchInstanceIdentity(ctx, cfg)
		if err == nil {
			return identity, nil
		}
		if !loggedWaiting {
			log.Printf("waiting for IMDS instance identity availability: %v", err)
			loggedWaiting = true
		}
		watchdog.observe(ctx, time.Now(), err)

		select {
		case <-ctx.Done():
			return instanceIdentity{}, fmt.Errorf("timed out waiting for IMDSv2: %w", ctx.Err())
		case <-ticker.C:
		}
	}
}

func (s *awsState) fetchInstanceIdentity(ctx context.Context, cfg config) (instanceIdentity, error) {
	client := s.metadataClientFor(cfg)

	output, err := client.GetInstanceIdentityDocument(ctx, &imds.GetInstanceIdentityDocumentInput{})
	if err != nil {
		return instanceIdentity{}, err
	}

	identity := instanceIdentity{
		DevpayProductCodes:      append([]string(nil), output.DevpayProductCodes...),
		MarketplaceProductCodes: append([]string(nil), output.MarketplaceProductCodes...),
		AvailabilityZone:        strings.TrimSpace(output.AvailabilityZone),
		PrivateIP:               strings.TrimSpace(output.PrivateIP),
		Version:                 strings.TrimSpace(output.Version),
		Region:                  strings.TrimSpace(output.Region),
		InstanceID:              strings.TrimSpace(output.InstanceID),
		BillingProducts:         append([]string(nil), output.BillingProducts...),
		InstanceType:            strings.TrimSpace(output.InstanceType),
		AccountID:               strings.TrimSpace(output.AccountID),
		PendingTime:             output.PendingTime,
		ImageID:                 strings.TrimSpace(output.ImageID),
		KernelID:                strings.TrimSpace(output.KernelID),
		RamdiskID:               strings.TrimSpace(output.RamdiskID),
		Architecture:            strings.TrimSpace(output.Architecture),
	}
	if identity.InstanceID == "" {
		return instanceIdentity{}, fmt.Errorf("received empty instance-id from IMDS")
	}
	if identity.Region == "" {
		return instanceIdentity{}, fmt.Errorf("received empty region from IMDS")
	}
	if !cfg.isFullMode() {
		return identity, nil
	}

	localHostname, found, err := s.fetchMetadataPath(ctx, cfg, imdsLocalHostnamePath)
	if err != nil {
		return instanceIdentity{}, err
	}
	if found {
		identity.LocalHostname = strings.TrimSpace(string(localHostname))
	}

	return identity, nil
}

func (s *awsState) enrichOptionalInstanceIdentity(ctx context.Context, cfg config, identity instanceIdentity) (instanceIdentity, error) {
	type optField struct {
		body  []byte
		found bool
	}
	publicIPTask := startAsync(func() (optField, error) {
		body, found, err := s.fetchMetadataPath(ctx, cfg, "public-ipv4")
		return optField{body: body, found: found}, err
	})
	lifecycleTask := startAsync(func() (optField, error) {
		body, found, err := s.fetchMetadataPath(ctx, cfg, "instance-life-cycle")
		return optField{body: body, found: found}, err
	})

	publicIPRes, err := publicIPTask.wait()
	if err != nil {
		return instanceIdentity{}, err
	}
	publicIP := ""
	if publicIPRes.found {
		publicIP = strings.TrimSpace(string(publicIPRes.body))
	}
	identity.PublicIPv4 = &publicIP

	lifecycleRes, err := lifecycleTask.wait()
	if err != nil {
		return instanceIdentity{}, err
	}
	lifecycle := ""
	if lifecycleRes.found {
		lifecycle = strings.TrimSpace(string(lifecycleRes.body))
	}
	identity.InstanceLifecycle = &lifecycle

	return identity, nil
}

func (s *awsState) fetchUserData(ctx context.Context, cfg config) ([]byte, error) {
	client := s.metadataClientFor(cfg)

	output, err := client.GetUserData(ctx, &imds.GetUserDataInput{})
	if err != nil {
		if imdsStatusCode(err) == 404 {
			return nil, nil
		}
		return nil, fmt.Errorf("read userdata from IMDS: %w", err)
	}

	return readIMDSContent(output.Content, "userdata")
}

func (s *awsState) fetchTemporaryPublicKey(ctx context.Context, cfg config) ([]byte, error) {
	body, found, err := s.fetchMetadataPath(ctx, cfg, filepath.ToSlash(filepath.Join(imdsPublicKeysMetadataPath, "0", imdsPublicKeySuffix)))
	if err != nil {
		return nil, err
	}
	if found && len(bytes.TrimSpace(body)) > 0 {
		return body, nil
	}

	indexBody, found, err := s.fetchMetadataPath(ctx, cfg, imdsPublicKeysMetadataPath+"/")
	if err != nil {
		return nil, err
	}
	if !found {
		return nil, nil
	}

	index, found := discoverPublicKeyIndex(indexBody)
	if !found {
		return nil, nil
	}

	return s.fetchMetadataPathRequired(ctx, cfg, filepath.ToSlash(filepath.Join(imdsPublicKeysMetadataPath, index, imdsPublicKeySuffix)))
}

func (s *awsState) fetchMetadataPath(ctx context.Context, cfg config, path string) ([]byte, bool, error) {
	client := s.metadataClientFor(cfg)

	output, err := client.GetMetadata(ctx, &imds.GetMetadataInput{Path: path})
	if err != nil {
		if imdsStatusCode(err) == 404 {
			return nil, false, nil
		}
		return nil, false, fmt.Errorf("read metadata path %s: %w", path, err)
	}

	body, err := readIMDSContent(output.Content, path)
	if err != nil {
		return nil, false, err
	}
	return body, true, nil
}

func (s *awsState) fetchMetadataPathRequired(ctx context.Context, cfg config, path string) ([]byte, error) {
	body, found, err := s.fetchMetadataPath(ctx, cfg, path)
	if err != nil {
		return nil, err
	}
	if !found {
		return nil, nil
	}
	return body, nil
}

func (s *awsState) prefetchMatchingBootstrap(ctx context.Context, cfg config, region string, raw []byte) (bool, error) {
	spec, matched, err := detectMonorepoBootstrapPrefetch(cfg.workDir, raw)
	if err != nil || !matched {
		return matched, err
	}

	s3Client, err := s.s3ClientFor(ctx, cfg, region)
	if err != nil {
		return true, err
	}

	// A few seconds into boot, DNS or the first connections to S3 can still
	// fail. User data waits for this download, so retries are bounded.
	ctx, cancel := context.WithTimeout(ctx, agentPrefetchRetryBudget)
	defer cancel()
	if err := downloadS3ObjectToFileWithRetry(ctx, s3Client, spec.S3Bucket, spec.S3Key, spec.DownloadedBinPath, agentPrefetchBackoff); err != nil {
		return true, err
	}
	if err := installBootstrapWrapper(spec.BootstrapPath, spec.DownloadedBinPath); err != nil {
		return true, err
	}

	log.Printf("prefetched RunsOn agent from s3://%s/%s to %s", spec.S3Bucket, spec.S3Key, spec.DownloadedBinPath)
	return true, nil
}

func (s *awsState) prefetchAgentConfigFiles(ctx context.Context, cfg config, identity instanceIdentity, raw []byte) error {
	s3Client, err := s.s3ClientFor(ctx, cfg, identity.Region)
	if err != nil {
		log.Printf("warning: failed to bootstrap S3 client for agent config prefetch: %v", err)
		return nil
	}

	return prefetchAgentConfigFilesWithClient(ctx, s3Client, identity, raw, runsOnInstanceConfigPath, runsOnRunnerConfigPath)
}

func prefetchAgentConfigFilesWithClient(ctx context.Context, client s3ObjectGetter, identity instanceIdentity, raw []byte, instanceConfigPath string, runnerConfigPath string) error {
	values, ok := extractBootstrapEnvValues(raw)
	if !ok {
		return nil
	}

	instanceConfigKey := fmt.Sprintf("runners/%s:%s/instance-config.json", values.RoleID, identity.InstanceID)
	if err := downloadS3ObjectToFile(ctx, client, values.S3BucketCache, instanceConfigKey, instanceConfigPath); err != nil {
		log.Printf("warning: failed to prefetch instance config from s3://%s/%s: %v", values.S3BucketCache, instanceConfigKey, err)
	}

	runnerConfigKey := fmt.Sprintf("runners/%s:%s/runner-config.json", values.RoleID, identity.InstanceID)
	if err := downloadS3ObjectToFile(ctx, client, values.S3BucketCache, runnerConfigKey, runnerConfigPath); err != nil {
		if isS3NotFound(err) {
			log.Printf("runner config not found in s3://%s/%s, skipping best-effort prefetch", values.S3BucketCache, runnerConfigKey)
			return nil
		}
		log.Printf("warning: failed to prefetch runner config from s3://%s/%s: %v", values.S3BucketCache, runnerConfigKey, err)
	}

	return nil
}

func (s *awsState) metadataClientFor(cfg config) *imds.Client {
	s.mu.Lock()
	defer s.mu.Unlock()

	if s.metadataClient != nil {
		return s.metadataClient
	}

	// The readiness loop already retries aggressively around IMDS availability,
	// so keep the per-attempt client bootstrap minimal and avoid extra SDK retries.
	s.metadataClient = imds.New(imds.Options{
		ClientEnableState:        imds.ClientEnabled,
		Endpoint:                 cfg.imdsBase,
		Retryer:                  retry.AddWithMaxAttempts(retry.NewStandard(), 1),
		DisableDefaultMaxBackoff: true,
	})
	return s.metadataClient
}

func (s *awsState) s3ClientEntryFor(ctx context.Context, cfg config, region string) *s3ClientEntry {
	s.mu.Lock()
	if entry, ok := s.s3Entries[region]; ok {
		s.mu.Unlock()
		return entry
	}
	entry := &s3ClientEntry{ready: make(chan struct{})}
	s.s3Entries[region] = entry
	s.mu.Unlock()

	go func() {
		defer close(entry.ready)
		awsCfg, err := awsconfig.LoadDefaultConfig(ctx, append(metadataLoadOptions(cfg), awsconfig.WithRegion(region))...)
		if err != nil {
			entry.err = fmt.Errorf("load AWS config for region %s: %w", region, err)
			return
		}
		awsCfg.Retryer = func() aws.Retryer {
			return retry.AddWithMaxAttempts(retry.NewStandard(), 1)
		}
		fullMode := cfg.isFullMode()
		resolver := newQuickRetryResolverWithDiscovery(dnsQueryTimeout, dnsQuickRetryWindow, func() []string {
			return upstreamNameserversForMode(fullMode, resolvedUpstreamConfig, defaultNetworkdLinksPath)
		})
		entry.creds = awsCfg.Credentials
		entry.client = s3.NewFromConfig(awsCfg, func(o *s3.Options) {
			o.HTTPClient = awshttp.NewBuildableClient().WithDialerOptions(func(d *net.Dialer) {
				d.Resolver = resolver
			})
		})
	}()
	return entry
}

func (s *awsState) s3ClientFor(ctx context.Context, cfg config, region string) (*s3.Client, error) {
	entry := s.s3ClientEntryFor(ctx, cfg, region)
	select {
	case <-entry.ready:
		return entry.client, entry.err
	case <-ctx.Done():
		return nil, ctx.Err()
	}
}

func (s *awsState) warmS3Client(ctx context.Context, cfg config, region string) {
	entry := s.s3ClientEntryFor(ctx, cfg, region)
	select {
	case <-entry.ready:
	case <-ctx.Done():
		return
	}
	if entry.err == nil && entry.creds != nil {
		_, _ = entry.creds.Retrieve(ctx)
	}
}

func metadataLoadOptions(cfg config) []func(*awsconfig.LoadOptions) error {
	options := []func(*awsconfig.LoadOptions) error{
		awsconfig.WithEC2IMDSClientEnableState(imds.ClientEnabled),
	}
	if cfg.imdsBase != "" {
		options = append(options, awsconfig.WithEC2IMDSEndpoint(cfg.imdsBase))
	}
	return options
}

func imdsStatusCode(err error) int {
	var responseErr *smithyhttp.ResponseError
	if errors.As(err, &responseErr) {
		return responseErr.HTTPStatusCode()
	}
	return 0
}

func readIMDSContent(content io.ReadCloser, label string) ([]byte, error) {
	defer content.Close()

	body, err := io.ReadAll(content)
	if err != nil {
		return nil, fmt.Errorf("read IMDS response for %s: %w", label, err)
	}
	return body, nil
}

func discoverPublicKeyIndex(body []byte) (string, bool) {
	for _, line := range strings.Split(string(bytes.TrimSpace(body)), "\n") {
		parts := strings.SplitN(strings.TrimSpace(line), "=", 2)
		if len(parts) == 2 && parts[0] != "" {
			return parts[0], true
		}
	}
	return "", false
}

func detectMonorepoBootstrapPrefetch(workDir string, raw []byte) (bootstrapPrefetchSpec, bool, error) {
	if spec, matched, err := detectSandboxdPrefetch(workDir, raw); matched {
		return spec, matched, err
	}
	script := string(raw)
	if !strings.Contains(script, `BOOTSTRAP_BIN="/usr/local/bin/runs-on-bootstrap-$RUNS_ON_BOOTSTRAP_TAG"`) ||
		!strings.Contains(script, `AGENT_BINARY_URL="$RUNS_ON_AGENT_S3_BUCKET/agent-linux-$(uname -m)"`) ||
		!strings.Contains(script, `cat <<'EOF' > /etc/systemd/system/runs-on-bootstrap.service`) {
		return bootstrapPrefetchSpec{}, false, nil
	}

	bootstrapTag, found := extractQuotedEnvAssignment(script, "RUNS_ON_BOOTSTRAP_TAG")
	if !found {
		return bootstrapPrefetchSpec{}, false, fmt.Errorf("matched RunsOn bootstrap template missing RUNS_ON_BOOTSTRAP_TAG")
	}
	agentS3URL, found := extractQuotedEnvAssignment(script, "RUNS_ON_AGENT_S3_BUCKET")
	if !found {
		return bootstrapPrefetchSpec{}, false, fmt.Errorf("matched RunsOn bootstrap template missing RUNS_ON_AGENT_S3_BUCKET")
	}

	agentBinaryName, err := agentArtifactNameForArch(runtime.GOARCH)
	if err != nil {
		return bootstrapPrefetchSpec{}, true, err
	}

	bucket, prefix, err := parseS3URL(agentS3URL)
	if err != nil {
		return bootstrapPrefetchSpec{}, true, err
	}
	key := agentBinaryName
	if prefix != "" {
		key = strings.TrimSuffix(prefix, "/") + "/" + agentBinaryName
	}

	return bootstrapPrefetchSpec{
		BootstrapTag:      bootstrapTag,
		BootstrapPath:     filepath.Join("/usr/local/bin", "runs-on-bootstrap-"+bootstrapTag),
		AgentBinaryName:   agentBinaryName,
		S3Bucket:          bucket,
		S3Key:             key,
		DownloadedBinPath: filepath.Join(workDir, "prefetched", bootstrapTag, agentBinaryName),
	}, true, nil
}

// detectSandboxdPrefetch matches the RunsOn v4 user data, whose
// runs-on-sandboxd unit runs the bootstrap on the stack bucket's sandboxd
// (monorepo terraform/modules/v4/user-data/linux.sh.tmpl).
func detectSandboxdPrefetch(workDir string, raw []byte) (bootstrapPrefetchSpec, bool, error) {
	script := string(raw)
	if !strings.Contains(script, `BOOTSTRAP_BIN="/usr/local/bin/runs-on-bootstrap-$RUNS_ON_BOOTSTRAP_TAG"`) ||
		!strings.Contains(script, `"$BOOTSTRAP_BIN" --exec "s3://$RUNS_ON_BUCKET/bin/sandboxd-linux-$(uname -m)"`) ||
		!strings.Contains(script, `cat <<'EOF' > /etc/systemd/system/runs-on-sandboxd.service`) {
		return bootstrapPrefetchSpec{}, false, nil
	}

	bootstrapTag, found := extractQuotedEnvAssignment(script, "RUNS_ON_BOOTSTRAP_TAG")
	if !found || bootstrapTag == "" {
		return bootstrapPrefetchSpec{}, true, fmt.Errorf("matched RunsOn sandboxd template missing RUNS_ON_BOOTSTRAP_TAG")
	}
	bucket, found := extractQuotedEnvAssignment(script, "RUNS_ON_BUCKET")
	if !found || bucket == "" || strings.ContainsAny(bucket, "/$") {
		return bootstrapPrefetchSpec{}, true, fmt.Errorf("matched RunsOn sandboxd template missing RUNS_ON_BUCKET")
	}
	agentName, err := agentArtifactNameForArch(runtime.GOARCH)
	if err != nil {
		return bootstrapPrefetchSpec{}, true, err
	}
	binaryName := "sandboxd" + strings.TrimPrefix(agentName, "agent")

	return bootstrapPrefetchSpec{
		BootstrapTag:      bootstrapTag,
		BootstrapPath:     filepath.Join("/usr/local/bin", "runs-on-bootstrap-"+bootstrapTag),
		AgentBinaryName:   binaryName,
		S3Bucket:          bucket,
		S3Key:             "bin/" + binaryName,
		DownloadedBinPath: filepath.Join(workDir, "prefetched", bootstrapTag, binaryName),
	}, true, nil
}

func extractQuotedEnvAssignment(script string, key string) (string, bool) {
	prefix := key + `="`
	for _, line := range strings.Split(script, "\n") {
		line = strings.TrimSpace(line)
		if !strings.HasPrefix(line, prefix) || !strings.HasSuffix(line, `"`) {
			continue
		}
		return strings.TrimSuffix(strings.TrimPrefix(line, prefix), `"`), true
	}
	return "", false
}

func extractBootstrapEnvValues(raw []byte) (bootstrapEnvValues, bool) {
	script := string(raw)
	bucketCache, found := extractQuotedEnvAssignment(script, "RUNS_ON_S3_BUCKET_CACHE")
	if !found {
		return bootstrapEnvValues{}, false
	}
	roleID, found := extractQuotedEnvAssignment(script, "RUNS_ON_ROLE_ID")
	if !found {
		return bootstrapEnvValues{}, false
	}

	return bootstrapEnvValues{
		S3BucketCache: bucketCache,
		RoleID:        roleID,
	}, true
}

func parseS3URL(raw string) (bucket string, prefix string, err error) {
	if !strings.HasPrefix(raw, "s3://") {
		return "", "", fmt.Errorf("invalid s3 url %q", raw)
	}

	path := strings.TrimPrefix(raw, "s3://")
	if path == "" {
		return "", "", fmt.Errorf("invalid s3 url %q", raw)
	}

	parts := strings.SplitN(path, "/", 2)
	if strings.TrimSpace(parts[0]) == "" {
		return "", "", fmt.Errorf("invalid s3 url %q", raw)
	}

	bucket = parts[0]
	if len(parts) == 2 {
		prefix = strings.Trim(parts[1], "/")
	}
	return bucket, prefix, nil
}

func agentArtifactNameForArch(goArch string) (string, error) {
	switch goArch {
	case "amd64":
		return "agent-linux-x86_64", nil
	case "arm64":
		return "agent-linux-aarch64", nil
	default:
		return "", fmt.Errorf("unsupported runtime arch %q", goArch)
	}
}

func downloadS3ObjectToFile(ctx context.Context, client s3ObjectGetter, bucket string, key string, destPath string) error {
	if err := os.MkdirAll(filepath.Dir(destPath), 0o755); err != nil {
		return fmt.Errorf("create download directory for %s: %w", destPath, err)
	}

	output, err := client.GetObject(ctx, &s3.GetObjectInput{
		Bucket: aws.String(bucket),
		Key:    aws.String(key),
	})
	if err != nil {
		return fmt.Errorf("download s3://%s/%s: %w", bucket, key, err)
	}
	defer output.Body.Close()

	tempFile, err := os.CreateTemp(filepath.Dir(destPath), filepath.Base(destPath)+".tmp-*")
	if err != nil {
		return fmt.Errorf("create temp download file for %s: %w", destPath, err)
	}
	tempPath := tempFile.Name()
	defer func() { _ = os.Remove(tempPath) }()

	if _, err := io.Copy(tempFile, output.Body); err != nil {
		_ = tempFile.Close()
		return fmt.Errorf("write temp download file for %s: %w", destPath, err)
	}
	if err := tempFile.Close(); err != nil {
		return fmt.Errorf("close temp download file for %s: %w", destPath, err)
	}
	if err := os.Chmod(tempPath, 0o755); err != nil {
		return fmt.Errorf("chmod temp download file for %s: %w", destPath, err)
	}
	if err := os.Rename(tempPath, destPath); err != nil {
		return fmt.Errorf("rename temp download file for %s: %w", destPath, err)
	}
	return nil
}

// downloadS3ObjectToFileWithRetry retries until ctx ends, unless S3 answers
// with a status that a retry will not change, such as 403 or 404.
func downloadS3ObjectToFileWithRetry(ctx context.Context, client s3ObjectGetter, bucket string, key string, destPath string, backoff retryBackoff) error {
	delay := backoff.initial
	for attempt := 1; ; attempt++ {
		err := downloadS3ObjectToFile(ctx, client, bucket, key, destPath)
		if err == nil || !isRetryableS3Error(err) {
			return err
		}
		if ctx.Err() != nil {
			return fmt.Errorf("%w (gave up after %d attempts)", err, attempt)
		}
		log.Printf("warning: attempt %d failed, retrying in %s: %v", attempt, delay, err)
		select {
		case <-ctx.Done():
			return fmt.Errorf("%w (gave up after %d attempts)", err, attempt)
		case <-time.After(delay):
		}
		delay = min(2*delay, backoff.max)
	}
}

// isRetryableS3Error treats every failure to get an answer from S3 (DNS,
// connect, TLS, a dropped body) as transient. The SDK reports those as status
// 0. Once S3 answers, only 408, 429 and 5xx are worth retrying.
func isRetryableS3Error(err error) bool {
	var responseErr *smithyhttp.ResponseError
	if !errors.As(err, &responseErr) {
		return true
	}
	switch status := responseErr.HTTPStatusCode(); {
	case status == 0, status == http.StatusRequestTimeout, status == http.StatusTooManyRequests, status >= 500:
		return true
	default:
		return false
	}
}

func isS3NotFound(err error) bool {
	var responseErr *smithyhttp.ResponseError
	return errors.As(err, &responseErr) && responseErr.HTTPStatusCode() == 404
}

func installBootstrapWrapper(path string, downloadedAgentPath string) error {
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		return fmt.Errorf("create bootstrap wrapper directory for %s: %w", path, err)
	}

	body := fmt.Sprintf(
		"#!/bin/sh\nexec %s\n",
		strconv.Quote(downloadedAgentPath),
	)
	if err := writeExecutableFile(path, []byte(body)); err != nil {
		return fmt.Errorf("install bootstrap wrapper %s: %w", path, err)
	}
	return nil
}

func writeExecutableFile(path string, body []byte) error {
	tempFile, err := os.CreateTemp(filepath.Dir(path), filepath.Base(path)+".tmp-*")
	if err != nil {
		return err
	}
	tempPath := tempFile.Name()
	defer func() { _ = os.Remove(tempPath) }()

	if _, err := tempFile.Write(body); err != nil {
		_ = tempFile.Close()
		return err
	}
	if err := tempFile.Close(); err != nil {
		return err
	}
	if err := os.Chmod(tempPath, 0o755); err != nil {
		return err
	}
	return os.Rename(tempPath, path)
}
