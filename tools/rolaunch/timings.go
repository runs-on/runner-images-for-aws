package main

import (
	"bytes"
	"encoding/json"
	"fmt"
	"log"
	"os"
	"path/filepath"
	"sort"
	"sync"
	"time"
)

type Step struct {
	Name string
	Time time.Time
}

type timingRecorder struct {
	mu    sync.Mutex
	steps []Step
}

func newTimingRecorder() *timingRecorder {
	return &timingRecorder{}
}

func persistTimingMilestones(recorder *timingRecorder, path string) {
	if err := recorder.save(path); err != nil {
		log.Printf("warning: failed to save timing milestones to %s: %v", path, err)
	}
}

func (r *timingRecorder) add(name string, at ...time.Time) {
	r.mu.Lock()
	defer r.mu.Unlock()

	stepTime := time.Now().UTC()
	if len(at) > 0 {
		stepTime = at[0].UTC()
	}
	r.steps = append(r.steps, Step{Name: name, Time: stepTime})
}

func (r *timingRecorder) save(path string) error {
	if path == "" {
		return nil
	}

	r.mu.Lock()
	steps := append([]Step(nil), r.steps...)
	r.mu.Unlock()

	if len(steps) == 0 {
		return nil
	}

	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		return fmt.Errorf("create timings dir: %w", err)
	}

	existing, err := loadTimingSteps(path)
	if err != nil {
		return err
	}

	merged := append(existing, steps...)
	sort.SliceStable(merged, func(i, j int) bool {
		return merged[i].Time.Before(merged[j].Time)
	})
	merged = dedupeTimingSteps(merged)

	data, err := json.Marshal(merged)
	if err != nil {
		return fmt.Errorf("marshal timings: %w", err)
	}

	tempFile, err := os.CreateTemp(filepath.Dir(path), filepath.Base(path)+".tmp-*")
	if err != nil {
		return fmt.Errorf("create temp timings file: %w", err)
	}
	tempPath := tempFile.Name()
	defer func() { _ = os.Remove(tempPath) }()

	if _, err := tempFile.Write(data); err != nil {
		_ = tempFile.Close()
		return fmt.Errorf("write temp timings file: %w", err)
	}
	if err := tempFile.Close(); err != nil {
		return fmt.Errorf("close temp timings file: %w", err)
	}
	if err := os.Chmod(tempPath, 0o644); err != nil {
		return fmt.Errorf("chmod temp timings file: %w", err)
	}
	if err := os.Rename(tempPath, path); err != nil {
		return fmt.Errorf("rename timings file: %w", err)
	}
	return nil
}

func dedupeTimingSteps(steps []Step) []Step {
	if len(steps) == 0 {
		return nil
	}

	deduped := make([]Step, 0, len(steps))
	seen := make(map[string]struct{}, len(steps))
	for _, step := range steps {
		key := step.Name + "\x00" + step.Time.UTC().Format(time.RFC3339Nano)
		if _, ok := seen[key]; ok {
			continue
		}
		seen[key] = struct{}{}
		deduped = append(deduped, step)
	}
	return deduped
}

func loadTimingSteps(path string) ([]Step, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		if os.IsNotExist(err) {
			return nil, nil
		}
		return nil, fmt.Errorf("read timings file: %w", err)
	}
	if len(bytes.TrimSpace(data)) == 0 {
		return nil, nil
	}

	var steps []Step
	if err := json.Unmarshal(data, &steps); err != nil {
		return nil, fmt.Errorf("decode timings file: %w", err)
	}
	return steps, nil
}
