package main

import (
	"context"
	"encoding/binary"
	"fmt"
	"log"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"syscall"
)

type rootResizeResult struct {
	changed bool
	err     error
}

// The resize gets its own budget instead of the readiness deadline, which can
// be short enough (--timeout) to kill growpart or resize2fs on a slow volume.
func startRootFilesystemResize(ctx context.Context) <-chan rootResizeResult {
	done := make(chan rootResizeResult, 1)
	go func() {
		resizeCtx, cancel := context.WithTimeout(context.WithoutCancel(ctx), defaultRootResizeTimeout)
		defer cancel()
		changed, err := maybeResizeRootFilesystem(resizeCtx)
		done <- rootResizeResult{changed: changed, err: err}
		close(done)
	}()
	return done
}

func waitForRootFilesystemResize(done <-chan rootResizeResult) bool {
	if done == nil {
		return false
	}
	result := <-done
	if result.err != nil {
		log.Printf("warning: root filesystem resize skipped: %v", result.err)
		return false
	}
	return result.changed
}

// growPartition grows the partition to the end of its disk. sfdisk rewrites
// the table, moving a GPT backup header to the disk's new end, and partx
// tells the kernel the partition's new size: about 40 ms, where growpart
// takes 1 to 2 s at boot. growpart remains the fallback.
func growPartition(ctx context.Context, device, partNum string) error {
	_, sfdiskErr := exec.LookPath("sfdisk")
	_, partxErr := exec.LookPath("partx")
	if sfdiskErr == nil && partxErr == nil {
		cmd := exec.CommandContext(ctx, "sfdisk", "--force", "--quiet", "--no-reread", "--no-tell-kernel", "-N", partNum, device)
		cmd.Stdin = strings.NewReader(",+\n")
		out, err := cmd.CombinedOutput()
		if err == nil {
			out, err = exec.CommandContext(ctx, "partx", "--update", "--nr", partNum, device).CombinedOutput()
			if err != nil {
				// The table already holds the new size: growpart would see
				// nothing to change.
				return fmt.Errorf("partx --update %s %s failed: %w (output: %s)", device, partNum, err, strings.TrimSpace(string(out)))
			}
			log.Printf("partition %s of %s grown with sfdisk", partNum, device)
			return nil
		}
		log.Printf("warning: sfdisk could not grow %s %s, trying growpart: %v (%s)", device, partNum, err, strings.TrimSpace(string(out)))
	}

	if _, err := exec.LookPath("growpart"); err != nil {
		return fmt.Errorf("growpart not available: %w", err)
	}
	out, err := exec.CommandContext(ctx, "growpart", device, partNum).CombinedOutput()
	text := strings.TrimSpace(string(out))
	if err != nil {
		if strings.Contains(text, "NOCHANGE:") {
			log.Printf("growpart returned NOCHANGE, continuing: %s", text)
		} else {
			return fmt.Errorf("growpart %s %s failed: %w (output: %s)", device, partNum, err, text)
		}
	} else if text != "" {
		log.Printf("growpart output: %s", text)
	}
	if _, err := exec.LookPath("udevadm"); err == nil {
		if out, err := exec.CommandContext(ctx, "udevadm", "settle").CombinedOutput(); err != nil {
			log.Printf("warning: udevadm settle failed after growpart: %v (%s)", err, strings.TrimSpace(string(out)))
		}
	}
	return nil
}

func maybeResizeRootFilesystem(ctx context.Context) (bool, error) {
	rootPartition, fsType, err := rootMountInfo()
	if err != nil {
		return false, err
	}

	device, partNum, err := parseBlockDevicePartition(rootPartition)
	if err != nil {
		return false, err
	}

	partName := filepath.Base(rootPartition)
	diskName := filepath.Base(device)

	partSize, err := readSysfsSize(partName)
	if err != nil {
		return false, fmt.Errorf("read partition size for %s: %w", partName, err)
	}
	diskSectors, err := readSysfsBlockAttrInt(diskName, "size")
	if err != nil {
		return false, fmt.Errorf("read disk sectors for %s: %w", diskName, err)
	}
	partSectors, err := readSysfsBlockAttrInt(partName, "size")
	if err != nil {
		return false, fmt.Errorf("read partition sectors for %s: %w", partName, err)
	}
	partStartSectors, err := readSysfsStart(partName)
	if err != nil {
		return false, fmt.Errorf("read partition start for %s: %w", partName, err)
	}

	var fsSize int64
	if fsType == "ext2" || fsType == "ext3" || fsType == "ext4" {
		if sbSize, sbErr := ext4FilesystemSize(rootPartition); sbErr == nil && sbSize > 0 {
			fsSize = sbSize
		}
	}
	if fsSize <= 0 {
		var stat syscall.Statfs_t
		if err := syscall.Statfs("/", &stat); err != nil {
			return false, fmt.Errorf("statfs /: %w", err)
		}
		fsSize = int64(stat.Blocks) * int64(stat.Bsize)
	}

	growableSectors := growableSectorsAtEnd(diskSectors, partStartSectors, partSectors)
	needGrowpart := diskSectors > 0 && partSectors > 0 && growableSectors > diskSectors/100
	needResizeFsByGap := partSize > 0 && fsSize > 0 && (partSize-fsSize) > partSize/100
	needResizeFs := needGrowpart || needResizeFsByGap

	if !needGrowpart && !needResizeFs {
		return false, nil
	}

	log.Printf(
		"root resize needed: root=%s fs=%s part_start=%d part_size=%d fs_size=%d growable=%d needGrowpart=%v needResizeFs=%v",
		rootPartition,
		fsType,
		partStartSectors,
		partSize,
		fsSize,
		growableSectors*512,
		needGrowpart,
		needResizeFs,
	)

	if needGrowpart {
		if err := growPartition(ctx, device, partNum); err != nil {
			return false, err
		}
	}

	if !needResizeFs {
		return true, nil
	}

	var (
		cmdName string
		cmdArgs []string
	)

	switch fsType {
	case "ext2", "ext3", "ext4":
		cmdName = "resize2fs"
		cmdArgs = []string{rootPartition}
	case "xfs":
		cmdName = "xfs_growfs"
		cmdArgs = []string{"/"}
	default:
		log.Printf("warning: unsupported root filesystem %q, skipping resize", fsType)
		return false, nil
	}

	if _, err := exec.LookPath(cmdName); err != nil {
		return false, fmt.Errorf("%s not available: %w", cmdName, err)
	}

	out, err := exec.CommandContext(ctx, cmdName, cmdArgs...).CombinedOutput()
	text := strings.TrimSpace(string(out))
	if err != nil {
		return false, fmt.Errorf("%s failed: %w (output: %s)", cmdName, err, text)
	}
	if text != "" {
		log.Printf("%s output: %s", cmdName, text)
	}

	return true, nil
}

// ext4FilesystemSize reads the total filesystem byte size directly from the
// ext2/ext3/ext4 superblock at offset 1024. Unlike statfs(2), which subtracts
// ~3% metadata overhead and falsely triggers resize2fs on every unchanged
// volume, the superblock reports the true allocated block count.
func ext4FilesystemSize(devicePath string) (int64, error) {
	f, err := os.Open(devicePath)
	if err != nil {
		return 0, err
	}
	defer f.Close()

	var sb [512]byte
	if _, err := f.ReadAt(sb[:], 1024); err != nil {
		return 0, err
	}
	if magic := binary.LittleEndian.Uint16(sb[0x38:0x3a]); magic != 0xEF53 {
		return 0, fmt.Errorf("unexpected ext superblock magic 0x%x", magic)
	}
	logBlockSize := binary.LittleEndian.Uint32(sb[0x18:0x1c])
	if logBlockSize > 6 {
		return 0, fmt.Errorf("unsupported ext log block size %d", logBlockSize)
	}
	blockSize := uint64(1024) << logBlockSize
	blocks := uint64(binary.LittleEndian.Uint32(sb[0x04:0x08]))
	incompat := binary.LittleEndian.Uint32(sb[0x60:0x64])
	if incompat&0x80 != 0 {
		blocks |= uint64(binary.LittleEndian.Uint32(sb[0x150:0x154])) << 32
	}
	if blocks == 0 {
		return 0, fmt.Errorf("empty ext superblock block count")
	}
	return int64(blocks * blockSize), nil
}

func rootMountInfo() (string, string, error) {
	if source, fsType, err := rootMountInfoFromMountInfo("/proc/self/mountinfo", "/sys/dev/block"); err == nil {
		return source, fsType, nil
	}

	if out, err := exec.Command("findmnt", "-n", "-o", "SOURCE,FSTYPE", "/").CombinedOutput(); err == nil {
		fields := strings.Fields(strings.TrimSpace(string(out)))
		if len(fields) >= 2 {
			return fields[0], fields[1], nil
		}
	}

	raw, err := os.ReadFile("/proc/mounts")
	if err != nil {
		return "", "", fmt.Errorf("read /proc/mounts: %w", err)
	}

	for _, line := range strings.Split(string(raw), "\n") {
		fields := strings.Fields(line)
		if len(fields) >= 3 && fields[1] == "/" {
			return fields[0], fields[2], nil
		}
	}

	return "", "", fmt.Errorf("root mount not found in /proc/mounts")
}

func rootMountInfoFromMountInfo(mountInfoPath, sysDevBlockDir string) (string, string, error) {
	raw, err := os.ReadFile(mountInfoPath)
	if err != nil {
		return "", "", err
	}
	for _, line := range strings.Split(string(raw), "\n") {
		left, right, ok := strings.Cut(line, " - ")
		if !ok {
			continue
		}
		leftFields := strings.Fields(left)
		rightFields := strings.Fields(right)
		if len(leftFields) < 5 || len(rightFields) < 2 || leftFields[4] != "/" {
			continue
		}
		fsType := rightFields[0]
		source := rightFields[1]
		if source == "/dev/root" || !strings.HasPrefix(source, "/dev/") {
			if target, err := os.Readlink(filepath.Join(sysDevBlockDir, leftFields[2])); err == nil {
				source = filepath.Join("/dev", filepath.Base(target))
			}
		}
		if strings.HasPrefix(source, "/dev/") && source != "/dev/root" {
			return source, fsType, nil
		}
	}
	return "", "", fmt.Errorf("root mount not found in %s", mountInfoPath)
}

func parseBlockDevicePartition(rootPartition string) (string, string, error) {
	var matches []string

	if strings.Contains(rootPartition, "nvme") || strings.Contains(rootPartition, "mmcblk") {
		matches = regexp.MustCompile(`^(.+?)(p\d+)$`).FindStringSubmatch(rootPartition)
		if len(matches) == 3 {
			return matches[1], strings.TrimPrefix(matches[2], "p"), nil
		}
	} else {
		matches = regexp.MustCompile(`^(.+?)(\d+)$`).FindStringSubmatch(rootPartition)
		if len(matches) == 3 {
			return matches[1], matches[2], nil
		}
	}

	return "", "", fmt.Errorf("parse root block device %q", rootPartition)
}

func readSysfsBlockAttrInt(name, attr string) (int64, error) {
	data, err := os.ReadFile(filepath.Join("/sys/class/block", name, attr))
	if err != nil {
		return 0, err
	}
	value, err := strconv.ParseInt(strings.TrimSpace(string(data)), 10, 64)
	if err != nil {
		return 0, err
	}
	return value, nil
}

func readSysfsSize(name string) (int64, error) {
	sectors, err := readSysfsBlockAttrInt(name, "size")
	if err != nil {
		return 0, err
	}
	return sectors * 512, nil
}

func readSysfsStart(name string) (int64, error) {
	return readSysfsBlockAttrInt(name, "start")
}

func growableSectorsAtEnd(diskSectors, partStartSectors, partSectors int64) int64 {
	if diskSectors <= 0 || partSectors <= 0 || partStartSectors < 0 {
		return 0
	}

	growable := diskSectors - (partStartSectors + partSectors)
	if growable < 0 {
		return 0
	}

	return growable
}
