//go:build !windows

package fusefs

import (
	"context"
	"testing"

	"github.com/cloudflare/artifact-fs/internal/model"
	"github.com/jacobsa/fuse/fuseops"
)

// On a blobless clone, base files are indexed with SizeState="unknown" and
// SizeBytes=0. EnsureSize must hydrate the blob to learn the real size and
// backfill the snapshot so the second lookup is served from metadata.
func TestEnsureSizeHydratesUnknownBaseFile(t *testing.T) {
	snap := &fakeSnapshot{nodes: map[string]model.BaseNode{
		"f.txt": {Path: "f.txt", Type: "file", Mode: 0o644, ObjectOID: "blob", SizeState: "unknown"},
	}}
	r := newResolver(snap, &fakeOverlay{entries: map[string]model.OverlayEntry{}})
	hyd := &fakeSymlinkHydrator{size: 42}
	e := &Engine{Resolver: r, Overlay: r.Overlay, Hydrator: hyd}

	size, err := e.EnsureSize(context.Background(), "f.txt")
	if err != nil {
		t.Fatal(err)
	}
	if size != 42 {
		t.Fatalf("size = %d, want 42", size)
	}
	if hyd.calls != 1 {
		t.Fatalf("EnsureHydrated calls = %d, want 1", hyd.calls)
	}

	// Backfilled into the snapshot: the size is now "known".
	if got := snap.nodes["f.txt"]; got.SizeState != "known" || got.SizeBytes != 42 {
		t.Fatalf("snapshot node = %+v, want SizeState=known SizeBytes=42", got)
	}

	// Second resolution is served from metadata -- no further hydration.
	size, err = e.EnsureSize(context.Background(), "f.txt")
	if err != nil {
		t.Fatal(err)
	}
	if size != 42 {
		t.Fatalf("second size = %d, want 42", size)
	}
	if hyd.calls != 1 {
		t.Fatalf("EnsureHydrated calls after backfill = %d, want 1", hyd.calls)
	}
}

// A known-size base file must not trigger a hydration on stat.
func TestEnsureSizeKnownDoesNotHydrate(t *testing.T) {
	snap := &fakeSnapshot{nodes: map[string]model.BaseNode{
		"f.txt": {Path: "f.txt", Type: "file", Mode: 0o644, ObjectOID: "blob", SizeState: "known", SizeBytes: 9},
	}}
	r := newResolver(snap, &fakeOverlay{entries: map[string]model.OverlayEntry{}})
	hyd := &fakeSymlinkHydrator{size: 42}
	e := &Engine{Resolver: r, Overlay: r.Overlay, Hydrator: hyd}

	size, err := e.EnsureSize(context.Background(), "f.txt")
	if err != nil {
		t.Fatal(err)
	}
	if size != 9 {
		t.Fatalf("size = %d, want 9", size)
	}
	if hyd.calls != 0 {
		t.Fatalf("EnsureHydrated calls = %d, want 0", hyd.calls)
	}
}

// GetInodeAttributes must report the hydrated size for an unknown-size base
// file so the kernel issues reads and git's stat-cache sees a real size.
func TestGetInodeAttributesResolvesUnknownSize(t *testing.T) {
	snap := &fakeSnapshot{nodes: map[string]model.BaseNode{
		"f.txt": {Path: "f.txt", Type: "file", Mode: 0o644, ObjectOID: "blob", SizeState: "unknown"},
	}}
	r := newResolver(snap, &fakeOverlay{entries: map[string]model.OverlayEntry{}})
	hyd := &fakeSymlinkHydrator{size: 7}
	e := &Engine{Resolver: r, Overlay: r.Overlay, Hydrator: hyd}
	fs := NewArtifactFuse(model.RepoConfig{}, r, e)

	fs.mu.Lock()
	ref := fs.allocInode("f.txt", "file", 0o644)
	fs.mu.Unlock()

	op := &fuseops.GetInodeAttributesOp{Inode: ref.ID}
	if err := fs.GetInodeAttributes(context.Background(), op); err != nil {
		t.Fatal(err)
	}
	if op.Attributes.Size != 7 {
		t.Fatalf("attr size = %d, want 7", op.Attributes.Size)
	}
}
