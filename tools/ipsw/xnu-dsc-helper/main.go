// xnu-dsc-helper extracts individual dylibs out of the remote dyld shared
// cache of an IPSW using HTTP Range requests only. It opens the system cryptex
// DMG through ipsw's explore reader chain (ZIP -> AEA/DMG -> APFS), parses the
// primary dyld cache and only the subcache headers/mappings, then exports the
// requested images as standalone Mach-O files with all chained-fixup rebases
// and binds resolved.
package main

import (
	"bytes"
	"encoding/binary"
	"flag"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path"
	"path/filepath"
	"sort"
	"strconv"
	"strings"

	"github.com/blacktop/go-macho"
	"github.com/blacktop/go-macho/pkg/trie"
	"github.com/blacktop/ipsw/internal/explore"
	"github.com/blacktop/ipsw/pkg/dyld"
	"github.com/blacktop/ipsw/pkg/info"
	"github.com/blacktop/ipsw/pkg/plist"
)

func findEntry(s *explore.Session, d explore.Dir, name string) (explore.Entry, error) {
	es, err := s.List(d)
	if err != nil {
		return explore.Entry{}, err
	}
	for _, e := range es {
		if e.Name == name {
			return e, nil
		}
	}
	return explore.Entry{}, fs.ErrNotExist
}

func enter(s *explore.Session, d explore.Dir, name string) (explore.Dir, error) {
	e, err := findEntry(s, d, name)
	if err != nil {
		return nil, err
	}
	en, err := s.Enter(d, e)
	if err != nil {
		return nil, err
	}
	if en.Dir == nil {
		return nil, fmt.Errorf("%s is not a folder (%s)", name, en.Format)
	}
	return en.Dir, nil
}

func walk(s *explore.Session, d explore.Dir, parts ...string) (explore.Dir, error) {
	var err error
	for _, p := range parts {
		d, err = enter(s, d, p)
		if err != nil {
			return nil, fmt.Errorf("%s: %w", p, err)
		}
	}
	return d, nil
}

func systemDMG(s *explore.Session, device string) (string, error) {
	e, err := findEntry(s, s.Root, "BuildManifest.plist")
	if err != nil {
		return "", err
	}
	data, err := s.ReadFile(s.Root, e)
	if err != nil {
		return "", err
	}
	parsed, err := plist.ParseBuildManifest(data)
	if err != nil {
		return "", err
	}
	i, err := (&info.Info{Plists: &plist.Plists{BuildManifest: parsed}}).ForDevice(device)
	if err != nil {
		return "", err
	}
	return dyld.DscDMGPath(i, dyld.SystemOSDscDMG)
}

func readVA(f *dyld.File, addr uint64, n int) ([]byte, error) {
	if n <= 0 {
		return nil, nil
	}
	buf := make([]byte, n)
	done := 0
	for done < n {
		uuid, off, err := f.GetOffset(addr + uint64(done))
		if err != nil {
			return nil, err
		}
		chunk := n - done
		if chunk > 0x1000 {
			chunk = 0x1000
		}
		b, err := f.ReadBytesForUUID(uuid, int64(off), uint64(chunk))
		if err != nil {
			return nil, err
		}
		copy(buf[done:], b)
		done += chunk
	}
	return buf, nil
}

func readCStringVA(f *dyld.File, addr uint64, max int) (string, error) {
	var out []byte
	for len(out) < max {
		n := max - len(out)
		if n > 256 {
			n = 256
		}
		b, err := readVA(f, addr+uint64(len(out)), n)
		if err != nil {
			return "", err
		}
		for _, c := range b {
			if c == 0 {
				return string(out), nil
			}
			out = append(out, c)
		}
	}
	return string(out), nil
}

type rawSeg struct {
	name     string
	vmaddr   uint64
	vmsize   uint64
	fileoff  uint64
	filesize uint64
	maxprot  uint32
	initprot uint32
	flags    uint32
	cmd      []byte // whole LC_SEGMENT_64 including section commands
}

type layer struct {
	path         string
	image        *dyld.CacheImage
	base         uint64
	segs         []rawSeg
	deps         []string // ordinal order: LOAD, LAZY, WEAK, REEXPORT, UPWARD
	reexportDeps []string
	exports      map[string]trie.TrieExport
}

type gotSlot struct {
	off    uint32
	target uint64
}

type segSpan struct {
	start, end uint64
}

type dscCtx struct {
	f             *dyld.File
	slide         uint64
	layers        map[string]*layer
	byImage       map[*dyld.CacheImage]*layer
	warned        map[string]bool
	binds         map[string]map[string]map[uint64]uint64 // image -> segment -> rel -> target
	gotByPage     map[uint64][]gotSlot                    // GOT page VA -> slots patched by patch table
	adrpPages     map[uint64]bool                         // pages targeted by ADRP in exported __TEXT
	branchTargets map[uint64]bool                         // direct B/BL targets outside images (shared stubs)
	exportedSegs  []segSpan
	stubMaps      []stubMapping
	coveredPages  map[uint64]bool
	unslidTargets map[uint64]bool
}

type stubMapping struct {
	va   uint64
	data []byte
}

func newDSCCtx(f *dyld.File, slide uint64) *dscCtx {
	return &dscCtx{
		f:             f,
		slide:         slide,
		layers:        make(map[string]*layer),
		byImage:       make(map[*dyld.CacheImage]*layer),
		warned:        make(map[string]bool),
		binds:         make(map[string]map[string]map[uint64]uint64),
		gotByPage:     make(map[uint64][]gotSlot),
		adrpPages:     make(map[uint64]bool),
		branchTargets: make(map[uint64]bool),
		coveredPages:  make(map[uint64]bool),
		unslidTargets: make(map[uint64]bool),
	}
}

func (c *dscCtx) warn(format string, args ...any) {
	msg := fmt.Sprintf(format, args...)
	if c.warned[msg] {
		return
	}
	c.warned[msg] = true
	fmt.Fprintln(os.Stderr, "warning:", msg)
}

func (c *dscCtx) loadLayer(name string) (*layer, error) {
	if l, ok := c.layers[name]; ok {
		return l, nil
	}
	img, err := c.f.Image(name)
	if err != nil {
		return nil, err
	}
	if l, ok := c.byImage[img]; ok {
		c.layers[name] = l
		return l, nil
	}
	l := &layer{path: img.Name, image: img, base: img.LoadAddress}
	base := img.LoadAddress
	hdr, err := readVA(c.f, base, 32)
	if err != nil {
		return nil, fmt.Errorf("%s: header: %w", img.Name, err)
	}
	if u32(hdr) != 0xfeedfacf {
		return nil, fmt.Errorf("%s: bad Mach-O magic %#x", img.Name, u32(hdr))
	}
	ncmds := u32(hdr[16:])
	sizeofcmds := u32(hdr[20:])
	cmds, err := readVA(c.f, base+32, int(sizeofcmds))
	if err != nil {
		return nil, fmt.Errorf("%s: load commands: %w", img.Name, err)
	}
	var exportOff, exportSize uint32
	haveExport := false
	off := 0
	for i := 0; i < int(ncmds) && off+8 <= len(cmds); i++ {
		cmd := u32(cmds[off:])
		size := u32(cmds[off+4:])
		if size < 8 || off+int(size) > len(cmds) {
			break
		}
		cmdBytes := cmds[off : off+int(size)]
		switch cmd {
		case 0x19: // LC_SEGMENT_64
			if len(cmdBytes) >= 72 {
				cp := make([]byte, len(cmdBytes))
				copy(cp, cmdBytes)
				l.segs = append(l.segs, rawSeg{
					name:     strings.TrimRight(string(cmdBytes[8:24]), "\x00"),
					vmaddr:   u64(cmdBytes[24:]),
					vmsize:   u64(cmdBytes[32:]),
					fileoff:  u64(cmdBytes[40:]),
					filesize: u64(cmdBytes[48:]),
					maxprot:  u32(cmdBytes[56:]),
					initprot: u32(cmdBytes[60:]),
					flags:    u32(cmdBytes[68:]),
					cmd:      cp,
				})
			}
		case 0xc, 0x20, 0x80000018, 0x8000001f, 0x80000023: // dylib commands
			no := u32(cmdBytes[8:])
			dep := ""
			if int(no) < len(cmdBytes) {
				dep = string(cmdBytes[no:])
				if j := strings.IndexByte(dep, 0); j >= 0 {
					dep = dep[:j]
				}
			}
			if dep != "" {
				l.deps = append(l.deps, dep)
				if cmd == 0x8000001f { // LC_REEXPORT_DYLIB
					l.reexportDeps = append(l.reexportDeps, dep)
				}
			}
		case 0x80000033: // LC_DYLD_EXPORTS_TRIE
			exportOff, exportSize, haveExport = u32(cmdBytes[8:]), u32(cmdBytes[12:]), true
		case 0x22, 0x80000022: // LC_DYLD_INFO(_ONLY)
			if !haveExport {
				exportOff, exportSize, haveExport = u32(cmdBytes[40:]), u32(cmdBytes[44:]), true
			}
		}
		off += int(size)
	}
	// Read the export trie and fixup payloads from the __LINKEDIT subcache.
	var linkSeg *rawSeg
	for i := range l.segs {
		if l.segs[i].name == "__LINKEDIT" {
			linkSeg = &l.segs[i]
			break
		}
	}
	if linkSeg == nil {
		return nil, fmt.Errorf("%s: no __LINKEDIT segment", img.Name)
	}
	linkUUID, _, err := c.f.GetOffset(linkSeg.vmaddr)
	if err != nil {
		return nil, fmt.Errorf("%s: linkedit uuid: %w", img.Name, err)
	}
	if haveExport && exportSize > 0 {
		tb, err := c.f.ReadBytesForUUID(linkUUID, int64(exportOff), uint64(exportSize))
		if err != nil {
			return nil, fmt.Errorf("%s: export trie: %w", img.Name, err)
		}
		exps, err := trie.ParseTrieExports(bytes.NewReader(tb), 0)
		if err != nil {
			return nil, fmt.Errorf("%s: parse export trie: %w", img.Name, err)
		}
		l.exports = make(map[string]trie.TrieExport, len(exps))
		for _, e := range exps {
			l.exports[e.Name] = e
		}
	}
	c.layers[name] = l
	c.byImage[img] = l
	return l, nil
}

func (l *layer) resolveExport(c *dscCtx, name string, depth int) (uint64, *layer, error) {
	if depth > 32 {
		return 0, nil, fmt.Errorf("export resolution depth exceeded for %s", name)
	}
	if exp, ok := l.exports[name]; ok {
		if exp.Flags.ReExport() {
			ord := int(exp.Other)
			if ord < 1 || ord > len(l.deps) {
				return 0, nil, fmt.Errorf("%s: reexport %s has bad ordinal %d", l.path, name, ord)
			}
			imp := exp.ReExport
			if imp == "" {
				imp = name
			}
			dl, err := c.loadLayer(l.deps[ord-1])
			if err != nil {
				return 0, nil, err
			}
			return dl.resolveExport(c, imp, depth+1)
		}
		if exp.Flags.Absolute() {
			return exp.Address, l, nil
		}
		return l.base + exp.Address, l, nil
	}
	for _, dep := range l.reexportDeps {
		dl, err := c.loadLayer(dep)
		if err != nil {
			continue
		}
		if addr, from, err := dl.resolveExport(c, name, depth+1); err == nil {
			return addr, from, nil
		}
	}
	return 0, nil, fs.ErrNotExist
}

func (c *dscCtx) resolveBind(l *layer, ordinal int, name string) (uint64, *layer, error) {
	if ordinal == 0 {
		return l.resolveExport(c, name, 0)
	}
	if ordinal > 0 {
		if ordinal > len(l.deps) {
			return 0, nil, fmt.Errorf("%s: dependency ordinal %d out of range for %s", l.path, ordinal, name)
		}
		dl, err := c.loadLayer(l.deps[ordinal-1])
		if err != nil {
			return 0, nil, err
		}
		return dl.resolveExport(c, name, 0)
	}
	// BIND_SPECIAL_DYLIB_FLAT_LOOKUP (-2) / WEAK_LOOKUP (-3)
	if ordinal == -2 || ordinal == -3 {
		if addr, from, err := l.resolveExport(c, name, 0); err == nil {
			return addr, from, nil
		}
		for _, dep := range l.deps {
			dl, err := c.loadLayer(dep)
			if err != nil {
				continue
			}
			if addr, from, err := dl.resolveExport(c, name, 0); err == nil {
				return addr, from, nil
			}
		}
	}
	return 0, nil, fmt.Errorf("unresolved special ordinal %d for %s", ordinal, name)
}

func (l *layer) segmentForOffset(off uint64) (*rawSeg, uint64) {
	for i := range l.segs {
		s := &l.segs[i]
		if off >= s.vmaddr && off < s.vmaddr+s.vmsize {
			return s, off - s.vmaddr
		}
	}
	for i := range l.segs {
		s := &l.segs[i]
		if off >= s.fileoff && off < s.fileoff+s.filesize {
			return s, off - s.fileoff
		}
	}
	return nil, 0
}

// minimalExport writes a standalone Mach-O holding the cache image's segments
// (with cache slide rebases and chained-fixup binds applied) plus its raw
// export trie. It never touches LC_SYMTAB, so it never reads the shared cache's
// giant string table.
func loadPatchTable(c *dscCtx, dylibs []string) error {
	f := c.f
	h := f.Headers[f.UUID]
	if h.PatchInfoAddr == 0 {
		return nil
	}
	uuid, off, err := f.GetOffset(h.PatchInfoAddr)
	if err != nil {
		return err
	}
	pi, err := f.ReadBytesForUUID(uuid, int64(off), 0xc0)
	if err != nil {
		return err
	}
	tableArrayAddr := u64(pi[0x08:])
	tableArrayCount := u64(pi[0x10:])
	imageExportsAddr := u64(pi[0x18:])
	imageExportsCount := u64(pi[0x20:])
	clientsAddr := u64(pi[0x28:])
	clientsCount := u64(pi[0x30:])
	clientExportsAddr := u64(pi[0x38:])
	clientExportsCount := u64(pi[0x40:])
	locationsAddr := u64(pi[0x48:])
	locationsCount := u64(pi[0x50:])
	gotClientsAddr := u64(pi[0x68:])
	gotClientsCount := u64(pi[0x70:])
	gotClientExportsAddr := u64(pi[0x78:])
	gotClientExportsCount := u64(pi[0x80:])
	gotLocationAddr := u64(pi[0x88:])
	gotLocationCount := u64(pi[0x90:])
	fmt.Fprintf(os.Stderr, "patchInfo v%d: tables=%d clients=%d exports=%d locs=%d gotClients=%d gotExports=%d gotLocs=%d\n",
		u32(pi), tableArrayCount, clientsCount, imageExportsCount, locationsCount, gotClientsCount, gotClientExportsCount, gotLocationCount)

	requested := make(map[string]bool, 2*len(dylibs))
	for _, dn := range dylibs {
		requested[dn] = true
		requested[path.Base(dn)] = true
	}
	reqIdx := make(map[int]bool)
	for i := range f.Images {
		name := f.Images[i].Name
		if requested[name] || requested[path.Base(name)] {
			reqIdx[i] = true
		}
	}
	if len(reqIdx) == 0 {
		return nil
	}

	readVA := func(addr, size uint64) ([]byte, error) {
		if size == 0 {
			return nil, nil
		}
		u, o, err := f.GetOffset(addr)
		if err != nil {
			return nil, err
		}
		return f.ReadBytesForUUID(u, int64(o), size)
	}
	tables, err := readVA(tableArrayAddr, tableArrayCount*16)
	if err != nil {
		return fmt.Errorf("patch tables: %w", err)
	}
	imageExports, err := readVA(imageExportsAddr, imageExportsCount*8)
	if err != nil {
		return fmt.Errorf("image exports: %w", err)
	}
	clients, err := readVA(clientsAddr, clientsCount*12)
	if err != nil {
		return fmt.Errorf("clients: %w", err)
	}
	clientExports, err := readVA(clientExportsAddr, clientExportsCount*12)
	if err != nil {
		return fmt.Errorf("client exports: %w", err)
	}
	var locs []byte
	if os.Getenv("XNU_SKIP_STD_LOCS") == "" {
		locs, err = readVA(locationsAddr, locationsCount*8)
		if err != nil {
			return fmt.Errorf("locations: %w", err)
		}
	}
	gotClients, err := readVA(gotClientsAddr, gotClientsCount*8)
	if err != nil {
		return fmt.Errorf("GOT clients: %w", err)
	}
	gotClientExports, err := readVA(gotClientExportsAddr, gotClientExportsCount*12)
	if err != nil {
		return fmt.Errorf("GOT client exports: %w", err)
	}
	gotLocs, err := readVA(gotLocationAddr, gotLocationCount*16)
	if err != nil {
		return fmt.Errorf("GOT locations: %w", err)
	}

	// Load the requested client images and index their segment VM ranges so
	// GOT use addresses can be attributed to the right image.
	type segRange struct {
		start, end uint64
		clientIdx  int
	}
	var segRanges []segRange
	for idx := range reqIdx {
		cl, err := c.loadLayer(f.Images[idx].Name)
		if err != nil {
			c.warn("load client %s: %v", f.Images[idx].Name, err)
			continue
		}
		for _, sg := range cl.segs {
			if sg.vmsize == 0 || sg.name == "__PAGEZERO" {
				continue
			}
			segRanges = append(segRanges, segRange{sg.vmaddr, sg.vmaddr + sg.vmsize, idx})
		}
	}
	sort.Slice(segRanges, func(a, b int) bool { return segRanges[a].start < segRanges[b].start })
	findSeg := func(va uint64) *segRange {
		lo, hi := 0, len(segRanges)
		for lo < hi {
			mid := (lo + hi) / 2
			if segRanges[mid].start <= va {
				lo = mid + 1
			} else {
				hi = mid
			}
		}
		if lo == 0 {
			return nil
		}
		sr := &segRanges[lo-1]
		if va < sr.end {
			return sr
		}
		return nil
	}

	// Apply one resolved use site to the client image's segment data.
	added := 0
	stdBinds := 0
	gotBinds := 0
	addUse := func(clientIdx, implIdx int, implOff uint32, relOff, addend uint64) {
		if implIdx < 0 || implIdx >= len(f.Images) || clientIdx < 0 || clientIdx >= len(f.Images) {
			return
		}
		cl, err := c.loadLayer(f.Images[clientIdx].Name)
		if err != nil {
			c.warn("patch client %s: %v", f.Images[clientIdx].Name, err)
			return
		}
		va := cl.base + relOff
		seg, rel := cl.segmentForOffset(va)
		if seg == nil {
			c.warn("%s: patch at %#x outside segments", cl.path, va)
			return
		}
		target := f.Images[implIdx].LoadAddress + uint64(implOff) + addend + c.slide
		if c.binds[cl.path] == nil {
			c.binds[cl.path] = make(map[string]map[uint64]uint64)
		}
		if c.binds[cl.path][seg.name] == nil {
			c.binds[cl.path][seg.name] = make(map[uint64]uint64)
		}
		c.binds[cl.path][seg.name][rel] = target
		added++
	}
	addendOf := func(loc uint32) uint64 {
		if loc&1 != 0 {
			return uint64((loc >> 9) & 0x1f)
		}
		return uint64((loc >> 9) & 0x7fffff)
	}

	// Standard patch table: tables[implIdx] -> clients -> clientExports -> locs.
	// Only read the location slices belonging to requested client images.
	for imgIdx := 0; uint64(imgIdx) < tableArrayCount; imgIdx++ {
		t := tables[imgIdx*16:]
		clientStart, clientCount := u32(t), u32(t[4:])
		for ci := uint32(0); ci < clientCount; ci++ {
			co := uint64(clientStart+ci) * 12
			if co+12 > uint64(len(clients)) {
				break
			}
			cl := clients[co:]
			clientImage := int(u32(cl))
			if !reqIdx[clientImage] {
				continue
			}
			ceStart, ceCount := u32(cl[4:]), u32(cl[8:])
			for ei := uint32(0); ei < ceCount; ei++ {
				eo := uint64(ceStart+ei) * 12
				if eo+12 > uint64(len(clientExports)) {
					break
				}
				ce := clientExports[eo:]
				eidx := u32(ce)
				if uint64(eidx)*8+8 > uint64(len(imageExports)) {
					continue
				}
				implOff := u32(imageExports[uint64(eidx)*8:])
				ls, lc := u32(ce[4:]), u32(ce[8:])
				if lc == 0 || uint64(ls)+uint64(lc) > locationsCount {
					continue
				}
				if locs == nil {
					stdBinds += int(lc)
					continue
				}
				lb := locs[uint64(ls)*8:]
				for li := 0; li < int(lc); li++ {
					lr := lb[li*8:]
					stdBinds++
					addUse(clientImage, imgIdx, implOff, uint64(u32(lr)), addendOf(u32(lr[4:])))
				}
			}
		}
	}

	// GOT patch table: gotClients[implIdx] -> gotClientExports -> gotLocs.
	base := h.SharedRegionStart
	if len(f.Mappings[f.UUID]) > 0 {
		base = f.Mappings[f.UUID][0].Address
	}
	gotVisited := 0
	gotInRange := 0
	var gotMin, gotMax uint64 = ^uint64(0), 0
	for imgIdx := 0; uint64(imgIdx) < gotClientsCount; imgIdx++ {
		gc := gotClients[imgIdx*8:]
		ceStart, ceCount := u32(gc), u32(gc[4:])
		for ei := uint32(0); ei < ceCount; ei++ {
			eo := uint64(ceStart+ei) * 12
			if eo+12 > uint64(len(gotClientExports)) {
				break
			}
			ce := gotClientExports[eo:]
			eidx := u32(ce)
			if uint64(eidx)*8+8 > uint64(len(imageExports)) {
				continue
			}
			implOff := u32(imageExports[uint64(eidx)*8:])
			ls, lc := u32(ce[4:]), u32(ce[8:])
			for li := uint32(0); li < lc; li++ {
				lo := uint64(ls+li) * 16
				if lo+16 > uint64(len(gotLocs)) {
					break
				}
				lr := gotLocs[lo:]
				gotVisited++
				off := u64(lr)
				if off < gotMin {
					gotMin = off
				}
				if off > gotMax {
					gotMax = off
				}
				useVA := base + off
				if useVA >= h.SharedRegionStart && useVA < h.SharedRegionStart+h.SharedRegionSize {
					gotInRange++
				}
				addend := addendOf(u32(lr[8:]))
				// Every GOT slot belongs to a cache-wide coalesced GOT chunk,
				// which lives outside any image's LC_SEGMENT range. Record
				// its resolved target so callers can materialize those pages.
				page := useVA &^ 0xfff
				c.gotByPage[page] = append(c.gotByPage[page], gotSlot{
					off:    uint32(useVA & 0xfff),
					target: f.Images[imgIdx].LoadAddress + uint64(implOff) + addend + c.slide,
				})
				if sr := findSeg(useVA); sr != nil {
					gotBinds++
					addUse(sr.clientIdx, imgIdx, implOff, useVA-f.Images[sr.clientIdx].LoadAddress, addend)
				}
			}
		}
	}
	fmt.Fprintf(os.Stderr, "patchInfo: base=%#x sharedStart=%#x stdUseSites=%d gotVisited=%d gotInRange=%d gotMin=%#x gotMax=%#x segRanges=%d gotUseSites=%d bindsApplied=%d requestedImages=%d\n",
		base, h.SharedRegionStart, stdBinds, gotVisited, gotInRange, gotMin, gotMax, len(segRanges), gotBinds, added, len(reqIdx))
	return nil
}

// scanAdrpPages records every 4K page targeted by an ADRP instruction in an
// executable segment. Cache code references coalesced GOT chunks (which are
// not inside any image's segments) through such pages.
func scanAdrpPages(c *dscCtx, base uint64, text []byte) {
	for i := 0; i+4 <= len(text); i += 4 {
		w := binary.LittleEndian.Uint32(text[i:])
		pc := base + uint64(i)
		if w&0x9f00_0000 == 0x9000_0000 {
			immlo := uint32((w >> 29) & 3)
			immhi := uint32((w >> 5) & 0x7ffff)
			imm21 := (immhi << 2) | immlo
			if imm21&0x100000 != 0 {
				imm21 |= 0xffe0_0000
			}
			page := (pc &^ 0xfff) + uint64(int64(int32(imm21))<<12)
			c.adrpPages[page] = true
			continue
		}
		if w&0xfc00_0000 == 0x1400_0000 || w&0xfc00_0000 == 0x9400_0000 { // B / BL
			imm26 := w & 0x03ff_ffff
			if imm26&0x0200_0000 != 0 {
				imm26 |= 0xfc00_0000
			}
			c.branchTargets[pc+uint64(int64(int32(imm26))<<2)] = true
		}
	}
}

// writeGotPages emits a compact blob of 4K pages holding the coalesced GOT
// chunks referenced by the exported images' code, with every patch-table GOT
// slot filled in with its resolved (slid) target.
// Layout: magic "XGTP" (u32), page count (u32), then {va u64, 4096 bytes}.
func writeGotPages(c *dscCtx, outPath string) error {
	pages := make([]uint64, 0, len(c.gotByPage))
	for page := range c.gotByPage {
		pages = append(pages, page)
		c.coveredPages[page] = true
	}
	sort.Slice(pages, func(a, b int) bool { return pages[a] < pages[b] })
	var buf bytes.Buffer
	magic := make([]byte, 8)
	binary.LittleEndian.PutUint32(magic[0:], 0x50544758) // "XGTP"
	binary.LittleEndian.PutUint32(magic[4:], uint32(len(pages)))
	buf.Write(magic)
	pg := make([]byte, 0x1000)
	for _, page := range pages {
		clear(pg)
		for _, sl := range c.gotByPage[page] {
			if uint64(sl.off)+8 <= uint64(len(pg)) {
				binary.LittleEndian.PutUint64(pg[sl.off:], sl.target)
			}
		}
		hdr := make([]byte, 8)
		binary.LittleEndian.PutUint64(hdr, page)
		buf.Write(hdr)
		buf.Write(pg)
	}
	if err := os.WriteFile(outPath, buf.Bytes(), 0o644); err != nil {
		return err
	}
	fmt.Fprintf(os.Stderr, "gotpages: %d pages, %d bytes -> %s (got pages total=%d adrp pages=%d)\n",
		len(pages), buf.Len(), outPath, len(c.gotByPage), len(c.adrpPages))
	return nil
}

func extractStubs(c *dscCtx) {
	for uuid, maps := range c.f.MappingsWithSlideInfo {
		for _, m := range maps {
			if !m.Flags.IsTextStubs() || m.Size == 0 {
				continue
			}
			data, err := c.f.ReadBytesForUUID(uuid, int64(m.FileOffset), m.Size)
			if err != nil {
				c.warn("read stubs mapping at %#x: %v", m.Address, err)
				continue
			}
			c.stubMaps = append(c.stubMaps, stubMapping{va: m.Address, data: data})
			scanAdrpPages(c, m.Address, data)
			fmt.Fprintf(os.Stderr, "stubs mapping: %#x size=%#x\n", m.Address, len(data))
		}
	}
}

func appendStubPages(f *dyld.File, listPath, stubsPath string) error {
	rawList, err := os.ReadFile(listPath)
	if err != nil {
		return err
	}
	existing := make(map[uint64]bool)
	var outBuf bytes.Buffer
	oldCount := uint32(0)
	if old, err := os.ReadFile(stubsPath); err == nil && len(old) >= 8 && u32(old[0:]) == 0x42545358 {
		oldCount = u32(old[4:])
		outBuf.Write(old)
		off := 8
		for i := uint32(0); i < oldCount && off+4104 <= len(old); i++ {
			existing[u64(old[off:])&^0xfff] = true
			off += 4104
		}
	} else {
		hdr := make([]byte, 8)
		binary.LittleEndian.PutUint32(hdr[0:], 0x42545358) // "XSTB"
		outBuf.Write(hdr)
	}

	seen := make(map[uint64]bool)
	var queue []uint64
	for _, line := range strings.Split(string(rawList), "\n") {
		line = strings.TrimSpace(line)
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		v, err := strconv.ParseUint(line, 0, 64)
		if err != nil {
			return fmt.Errorf("bad VA %q: %w", line, err)
		}
		if seen[v] {
			continue
		}
		seen[v] = true
		queue = append(queue, v)
	}

	pageCache := make(map[uint64][]byte)
	added := uint32(0)
	visitedPages := make(map[uint64]bool)
	const maxPages = 64
	for len(queue) > 0 && added < maxPages {
		va := queue[0]
		queue = queue[1:]
		pg := va &^ 0xfff
		data, ok := pageCache[pg]
		if !ok {
			if visitedPages[pg] {
				continue
			}
			visitedPages[pg] = true
			uuid, off, err := f.GetOffset(pg)
			if err != nil {
				fmt.Fprintf(os.Stderr, "add-stubs: skip %#x: %v\n", pg, err)
				continue
			}
			data, err = f.ReadBytesForUUID(uuid, int64(off), 0x1000)
			if err != nil {
				fmt.Fprintf(os.Stderr, "add-stubs: read %#x failed: %v\n", pg, err)
				continue
			}
			if len(data) != 0x1000 {
				fmt.Fprintf(os.Stderr, "add-stubs: short read %#x: %d\n", pg, len(data))
				continue
			}
			pageCache[pg] = data
			if !existing[pg] {
				hdr := make([]byte, 8)
				binary.LittleEndian.PutUint64(hdr, pg)
				outBuf.Write(hdr)
				outBuf.Write(data)
				existing[pg] = true
				added++
				fmt.Fprintf(os.Stderr, "add-stubs: fetched %#x (added=%d)\n", pg, added)
			}
		}
		// When a specific entry-point VA (non-zero page offset) was given,
		// follow up to 8 instructions for transitive B/BL targets.
		entryOff := int(va & 0xfff)
		if entryOff != 0 {
			for k := 0; k < 8 && entryOff+k*4+4 <= 0x1000; k++ {
				w := u32(data[entryOff+k*4:])
				pc := va + uint64(k*4)
				fmt.Fprintf(os.Stderr, "add-stubs:   %#x: %08x\n", pc, w)
				if w&0xfc00_0000 == 0x1400_0000 || w&0xfc00_0000 == 0x9400_0000 {
					imm := w & 0x03ff_ffff
					if imm&0x0200_0000 != 0 {
						imm |= 0xfc00_0000
					}
					tgt := pc + uint64(int64(int32(imm))<<2)
					tpg := tgt &^ 0xfff
					if !existing[tpg] && !seen[tgt] {
						fmt.Fprintf(os.Stderr, "add-stubs: follow %#x -> %#x\n", pc, tgt)
						seen[tgt] = true
						queue = append(queue, tgt)
					}
				}
				if w == 0xd420_0020 || w == 0xd65f_03c0 || w == 0xd61f_0200 || w&0xfc00_0000 == 0x1400_0000 {
					break
				}
			}
		}
	}
	binary.LittleEndian.PutUint32(outBuf.Bytes()[4:], oldCount+added)
	if err := os.WriteFile(stubsPath, outBuf.Bytes(), 0o644); err != nil {
		return err
	}
	fmt.Fprintf(os.Stderr, "add-stubs: appended %d pages (total %d) -> %s\n", added, oldCount+added, stubsPath)
	return nil
}

func writeStubsPages(c *dscCtx, outPath string) error {
	var buf bytes.Buffer
	magic := make([]byte, 8)
	binary.LittleEndian.PutUint32(magic[0:], 0x42545358) // "XSTB"
	count := 0
	for _, m := range c.stubMaps {
		count += (len(m.data) + 0xfff) / 0x1000
	}
	binary.LittleEndian.PutUint32(magic[4:], uint32(count))
	buf.Write(magic)
	pg := make([]byte, 0x1000)
	for _, m := range c.stubMaps {
		for off := 0; off < len(m.data); off += 0x1000 {
			clear(pg)
			end := off + 0x1000
			if end > len(m.data) {
				end = len(m.data)
			}
			copy(pg, m.data[off:end])
			hdr := make([]byte, 8)
			binary.LittleEndian.PutUint64(hdr, m.va+uint64(off))
			buf.Write(hdr)
			buf.Write(pg)
		}
	}
	if err := os.WriteFile(outPath, buf.Bytes(), 0o644); err != nil {
		return err
	}
	fmt.Fprintf(os.Stderr, "stubs: %d pages, %d bytes -> %s\n", count, buf.Len(), outPath)
	return nil
}

// writeDataPages emits 4K cache pages (unslid VAs) targeted by segment/GOT
// pointers that were not already covered by exported dylib segments, stubs or
// GOT pages. Layout: magic "XDPG" (u32), count (u32), then {va u64, 4096 bytes}.
// Pages are grouped by subcache UUID, sorted by file offset, and coalesced
// across gaps up to 64 KiB so remote IPSW fetches issue far fewer Range requests.
func writeDataPages(c *dscCtx, outPath string) error {
	for _, m := range c.stubMaps {
		for off := 0; off < len(m.data); off += 0x1000 {
			c.coveredPages[m.va+uint64(off)] = true
		}
	}
	pages := make([]uint64, 0)
	for t := range c.unslidTargets {
		pg := t &^ 0xfff
		if pg < 0x180000000 || c.coveredPages[pg] {
			continue
		}
		c.coveredPages[pg] = true
		pages = append(pages, pg)
	}
	sort.Slice(pages, func(a, b int) bool { return pages[a] < pages[b] })

	type pgLoc struct {
		va  uint64
		off uint64
	}
	byUUID := make(map[string][]pgLoc)
	for _, pg := range pages {
		uuid, off, err := c.f.GetOffset(pg)
		if err != nil {
			continue
		}
		byUUID[uuid.String()] = append(byUUID[uuid.String()], pgLoc{va: pg, off: off})
	}
	uuids := make([]string, 0, len(byUUID))
	totalResolved := 0
	for u, list := range byUUID {
		sort.Slice(list, func(i, j int) bool { return list[i].off < list[j].off })
		byUUID[u] = list
		uuids = append(uuids, u)
		totalResolved += len(list)
	}
	sort.Strings(uuids)

	// Coalesce ranges within each subcache (merge gaps <= 64 KiB, cap run at 2 MiB).
	const maxGap = 64 * 1024
	const maxRun = 2 * 1024 * 1024
	type pgRun struct {
		uuid  string
		start uint64
		end   uint64
		locs  []pgLoc
	}
	var runs []pgRun
	for _, u := range uuids {
		list := byUUID[u]
		for i := 0; i < len(list); {
			r := pgRun{uuid: u, start: list[i].off, end: list[i].off + 0x1000, locs: []pgLoc{list[i]}}
			i++
			for i < len(list) {
				nextEnd := list[i].off + 0x1000
				if list[i].off <= r.end+maxGap && nextEnd-r.start <= maxRun {
					if nextEnd > r.end {
						r.end = nextEnd
					}
					r.locs = append(r.locs, list[i])
					i++
				} else {
					break
				}
			}
			runs = append(runs, r)
		}
	}
	fmt.Fprintf(os.Stderr, "datapages: %d/%d pages coalesced into %d runs\n", totalResolved, len(pages), len(runs))

	var buf bytes.Buffer
	hdr := make([]byte, 8)
	binary.LittleEndian.PutUint32(hdr[0:], 0x47504458) // "XDPG"
	binary.LittleEndian.PutUint32(hdr[4:], uint32(totalResolved))
	buf.Write(hdr)
	written := 0
	for ri, r := range runs {
		uuid, _, err := c.f.GetOffset(r.locs[0].va)
		if err != nil {
			continue
		}
		chunk, err := c.f.ReadBytesForUUID(uuid, int64(r.start), r.end-r.start)
		if err != nil {
			continue
		}
		for _, loc := range r.locs {
			rel := loc.off - r.start
			if rel+0x1000 > uint64(len(chunk)) {
				continue
			}
			h := make([]byte, 8)
			binary.LittleEndian.PutUint64(h, loc.va)
			buf.Write(h)
			buf.Write(chunk[rel : rel+0x1000])
			written++
		}
		if (ri+1)%50 == 0 || ri+1 == len(runs) {
			fmt.Fprintf(os.Stderr, "datapages: run %d/%d (%d pages written)\n", ri+1, len(runs), written)
		}
	}
	// Patch exact written count in header.
	binary.LittleEndian.PutUint32(buf.Bytes()[4:], uint32(written))
	if err := os.WriteFile(outPath, buf.Bytes(), 0o644); err != nil {
		return err
	}
	fmt.Fprintf(os.Stderr, "datapages: %d/%d pages (%d bytes) -> %s\n", written, len(pages), buf.Len(), outPath)
	return nil
}

func checkBranchTargets(c *dscCtx) {
	inSpan := func(va uint64, spans []segSpan) bool {
		for _, sp := range spans {
			if va >= sp.start && va < sp.end {
				return true
			}
		}
		return false
	}
	var stubSpans []segSpan
	for _, m := range c.stubMaps {
		stubSpans = append(stubSpans, segSpan{m.va &^ 0xfff, (m.va + uint64(len(m.data)) + 0xfff) &^ 0xfff})
	}
	missing := 0
	var sample []uint64
	for t := range c.branchTargets {
		if inSpan(t, c.exportedSegs) || inSpan(t, stubSpans) {
			continue
		}
		missing++
		if len(sample) < 8 {
			sample = append(sample, t)
		}
	}
	fmt.Fprintf(os.Stderr, "branch targets: %d total, %d outside exported images and stubs\n", len(c.branchTargets), missing)
	for _, t := range sample {
		fmt.Fprintf(os.Stderr, "  branch target sample: %#x\n", t)
	}
}

func minimalExport(c *dscCtx, l *layer, outPath string) error {
	f := c.f
	slide := c.slide
	base := l.base
	hdr, err := readVA(f, base, 32)
	if err != nil {
		return fmt.Errorf("read mach header: %w", err)
	}
	if u32(hdr) != 0xfeedfacf {
		return fmt.Errorf("unexpected magic %#x at %#x", u32(hdr), base)
	}
	cputype, cpusubtype := u32(hdr[4:]), u32(hdr[8:])
	filetype, flags := u32(hdr[12:]), u32(hdr[24:])

	if len(l.segs) == 0 {
		return fmt.Errorf("no segments")
	}
	// Re-read the raw segment and dylib commands (minimalExport is a standalone
	// convenience for callers that did not go through loadLayer).
	type outSeg struct {
		name     string
		vmaddr   uint64
		vmsize   uint64
		filesize uint64
		maxprot  uint32
		initprot uint32
		flags    uint32
		cmd      []byte
		data     []byte
	}
	segs := make([]rawSeg, len(l.segs))
	copy(segs, l.segs)

	// Resolve every chained-fixup bind into segment-relative patches.
	binds := make(map[string]map[uint64]uint64)
	for segName, entries := range c.binds[l.path] {
		if binds[segName] == nil {
			binds[segName] = make(map[uint64]uint64)
		}
		for rel, target := range entries {
			binds[segName][rel] = target
		}
	}

	// Read the export trie from the linkedit subcache file.
	var trie []byte
	{
		var linkSeg *rawSeg
		for i := range segs {
			if segs[i].name == "__LINKEDIT" {
				linkSeg = &segs[i]
				break
			}
		}
		if linkSeg == nil {
			return fmt.Errorf("no __LINKEDIT segment")
		}
		exportOff, exportSize, haveExport := uint32(0), uint32(0), false
		// Locate the export trie command again from the load commands.
		cmds, err := readVA(f, base+32, int(u32(hdr[20:])))
		if err != nil {
			return err
		}
		off := 0
		for i := 0; i < int(u32(hdr[16:])) && off+8 <= len(cmds); i++ {
			cmd := u32(cmds[off:])
			size := u32(cmds[off+4:])
			if size < 8 || off+int(size) > len(cmds) {
				break
			}
			switch cmd {
			case 0x80000033:
				exportOff, exportSize, haveExport = u32(cmds[off+8:]), u32(cmds[off+12:]), true
			case 0x22, 0x80000022:
				if !haveExport {
					exportOff, exportSize, haveExport = u32(cmds[off+40:]), u32(cmds[off+44:]), true
				}
			}
			off += int(size)
		}
		if haveExport && exportSize > 0 {
			uuid, _, err := f.GetOffset(linkSeg.vmaddr)
			if err != nil {
				return fmt.Errorf("linkedit uuid: %w", err)
			}
			trie, err = f.ReadBytesForUUID(uuid, int64(exportOff), uint64(exportSize))
			if err != nil {
				return fmt.Errorf("read export trie at %#x size %d: %w", exportOff, exportSize, err)
			}
		}
	}

	// Collect per-segment rebases from the cache slide info.
	rebases := make(map[string][]dyld.Rebase)
	for _, seg := range segs {
		if seg.filesize == 0 || seg.vmsize > 16<<20 {
			continue
		}
		ms := &macho.Segment{SegmentHeader: macho.SegmentHeader{
			Name:   seg.name,
			Addr:   seg.vmaddr,
			Filesz: seg.filesize,
		}}
		rs, err := l.image.SegmentRebases(ms)
		if err != nil {
			return fmt.Errorf("rebases %s: %w", seg.name, err)
		}
		rebases[seg.name] = rs
	}

	// Read segment data and apply slide rebases + binds.
	outSegs := make([]outSeg, 0, len(segs))
	for _, s := range segs {
		if s.name == "__LINKEDIT" {
			t := make([]byte, len(trie))
			copy(t, trie)
			vs := uint64(len(t))
			if vs == 0 {
				vs = 8
			}
			vs = (vs + 0x3fff) &^ 0x3fff
			outSegs = append(outSegs, outSeg{
				name: s.name, vmaddr: s.vmaddr, vmsize: vs, filesize: uint64(len(t)),
				maxprot: s.maxprot, initprot: s.initprot, flags: s.flags,
				cmd: s.cmd[:72:72], data: t,
			})
			continue
		}
		if s.name == "__PAGEZERO" || s.filesize == 0 || s.vmsize > 16<<20 {
			if s.vmsize > 16<<20 {
				c.warn("%s: omitting large segment %s (vmsize=%#x)", l.path, s.name, s.vmsize)
				c.exportedSegs = append(c.exportedSegs, segSpan{s.vmaddr &^ 0xfff, (s.vmaddr + s.vmsize + 0xfff) &^ 0xfff})
			}
			outSegs = append(outSegs, outSeg{
				name: s.name, vmaddr: s.vmaddr, vmsize: s.vmsize, filesize: 0,
				maxprot: s.maxprot, initprot: s.initprot, flags: s.flags,
				cmd: s.cmd,
			})
			continue
		}
		data, err := readVA(f, s.vmaddr, int(s.filesize))
		if err != nil {
			return fmt.Errorf("read segment %s: %w", s.name, err)
		}
		c.exportedSegs = append(c.exportedSegs, segSpan{s.vmaddr &^ 0xfff, (s.vmaddr + s.vmsize + 0xfff) &^ 0xfff})
		if s.name == "__TEXT" {
			scanAdrpPages(c, s.vmaddr, data)
		}
		for p := s.vmaddr &^ 0xfff; p < (s.vmaddr+uint64(len(data))+0xfff)&^0xfff; p += 0x1000 {
			c.coveredPages[p] = true
		}
		for _, r := range rebases[s.name] {
			if r.Target >= 0x180000000 {
				c.unslidTargets[r.Target] = true
			}
			if r.CacheVMAddress < s.vmaddr {
				continue
			}
			ro := r.CacheVMAddress - s.vmaddr
			if ro+8 <= uint64(len(data)) {
				target := r.Target
				if slide != 0 && target != 0 {
					target += slide
				}
				binary.LittleEndian.PutUint64(data[ro:], target)
			}
		}
		for ro, target := range binds[s.name] {
			if target >= c.slide && target-c.slide >= 0x180000000 {
				c.unslidTargets[target-c.slide] = true
			}
			if ro+8 <= uint64(len(data)) {
				binary.LittleEndian.PutUint64(data[ro:], target)
			}
		}
		outSegs = append(outSegs, outSeg{
			name: s.name, vmaddr: s.vmaddr, vmsize: s.vmsize, filesize: s.filesize,
			maxprot: s.maxprot, initprot: s.initprot, flags: s.flags,
			cmd: s.cmd, data: data,
		})
	}
	// Put __TEXT first so its file offset is 0.
	for i := range outSegs {
		if outSegs[i].name == "__TEXT" && i != 0 {
			t := outSegs[0]
			outSegs[0] = outSegs[i]
			outSegs[i] = t
			break
		}
	}

	// Build load commands with placeholder file offsets.
	var loads bytes.Buffer
	segLCOffs := make([]int, len(outSegs))
	for i, os := range outSegs {
		segLCOffs[i] = loads.Len()
		cc := make([]byte, len(os.cmd))
		copy(cc, os.cmd)
		if os.name == "__LINKEDIT" {
			cc = cc[:72]
			binary.LittleEndian.PutUint32(cc[64:], 0)
		}
		loads.Write(cc)
	}
	// Preserve dylib load commands (ID, LOAD, REEXPORT, ...) in original order.
	var depsCmds [][]byte
	{
		cmds, err := readVA(f, base+32, int(u32(hdr[20:])))
		if err != nil {
			return err
		}
		off := 0
		for i := 0; i < int(u32(hdr[16:])) && off+8 <= len(cmds); i++ {
			cmd := u32(cmds[off:])
			size := u32(cmds[off+4:])
			if size < 8 || off+int(size) > len(cmds) {
				break
			}
			switch cmd {
			case 0xc, 0xd, 0x20, 0x80000018, 0x8000001f, 0x80000023:
				cc := make([]byte, len(cmds[off:off+int(size)]))
				copy(cc, cmds[off:off+int(size)])
				depsCmds = append(depsCmds, cc)
			}
			off += int(size)
		}
	}
	for _, dc := range depsCmds {
		loads.Write(dc)
	}
	trieLoadOff := loads.Len()
	tl := make([]byte, 16)
	binary.LittleEndian.PutUint32(tl[0:], 0x80000033)
	binary.LittleEndian.PutUint32(tl[4:], 16)
	loads.Write(tl)

	lc := loads.Bytes()
	headerLen := uint64(32 + len(lc))
	// File offsets: __TEXT at 0, the rest after the header/load commands.
	var fileOff uint64
	if len(outSegs) > 0 && outSegs[0].name == "__TEXT" {
		if headerLen > uint64(len(outSegs[0].data)) {
			return fmt.Errorf("new load commands %d exceed __TEXT size %d", headerLen, len(outSegs[0].data))
		}
		fileOff = (uint64(len(outSegs[0].data)) + 0xfff) &^ 0xfff
	} else {
		fileOff = (headerLen + 0xfff) &^ 0xfff
	}
	segFileOffs := make([]uint64, len(outSegs))
	for i, os := range outSegs {
		if i == 0 && os.name == "__TEXT" {
			segFileOffs[i] = 0
			continue
		}
		if os.filesize == 0 {
			segFileOffs[i] = fileOff
			continue
		}
		segFileOffs[i] = fileOff
		fileOff += uint64(len(os.data))
		fileOff = (fileOff + 0xfff) &^ 0xfff
	}
	// Patch segment and section load commands.
	for i, os := range outSegs {
		cc := lc[segLCOffs[i]:]
		binary.LittleEndian.PutUint64(cc[40:], segFileOffs[i])
		binary.LittleEndian.PutUint64(cc[48:], os.filesize)
		if os.name == "__LINKEDIT" {
			binary.LittleEndian.PutUint64(cc[32:], os.vmsize)
			continue
		}
		nsects := int(u32(cc[64:]))
		for s := 0; s < nsects; s++ {
			sc := cc[72+s*80:]
			addr := u64(sc[32:])
			sflags := u32(sc[64:])
			typ := sflags & 0xff
			if typ == 0x1 || typ == 0xc || typ == 0x12 {
				binary.LittleEndian.PutUint32(sc[48:], 0)
			} else if addr >= os.vmaddr {
				binary.LittleEndian.PutUint32(sc[48:], uint32(segFileOffs[i]+(addr-os.vmaddr)))
			}
		}
	}
	// Patch LC_DYLD_EXPORTS_TRIE.
	trieCmd := lc[trieLoadOff : trieLoadOff+16]
	var linkOutOff uint64
	for i, os := range outSegs {
		if os.name == "__LINKEDIT" {
			linkOutOff = segFileOffs[i]
		}
	}
	binary.LittleEndian.PutUint32(trieCmd[8:], uint32(linkOutOff))
	binary.LittleEndian.PutUint32(trieCmd[12:], uint32(len(trie)))

	hdrOut := make([]byte, 32)
	binary.LittleEndian.PutUint32(hdrOut[0:], 0xfeedfacf)
	binary.LittleEndian.PutUint32(hdrOut[4:], cputype)
	binary.LittleEndian.PutUint32(hdrOut[8:], cpusubtype)
	binary.LittleEndian.PutUint32(hdrOut[12:], filetype)
	binary.LittleEndian.PutUint32(hdrOut[16:], uint32(len(outSegs)+len(depsCmds)+1))
	binary.LittleEndian.PutUint32(hdrOut[20:], uint32(len(lc)))
	binary.LittleEndian.PutUint32(hdrOut[24:], flags)
	buf := make([]byte, fileOff)
	for i, os := range outSegs {
		if len(os.data) == 0 {
			continue
		}
		copy(buf[segFileOffs[i]:], os.data)
	}
	if len(outSegs) > 0 && outSegs[0].name == "__TEXT" && uint64(len(outSegs[0].data)) > headerLen {
		copy(buf[0:], hdrOut)
		copy(buf[32:], lc)
	} else {
		copy(buf[0:], hdrOut)
		copy(buf[32:], lc)
	}
	if err := os.WriteFile(outPath, buf, 0o755); err != nil {
		return err
	}
	nbinds := 0
	for _, m := range binds {
		nbinds += len(m)
	}
	fmt.Fprintf(os.Stderr, "    minimal export: %s exportTrie=%d bytes, %d segs, %d dylibs, %d binds\n",
		filepath.Base(outPath), len(trie), len(outSegs), len(depsCmds), nbinds)
	return nil
}

func u32(b []byte) uint32 { return binary.LittleEndian.Uint32(b) }
func u64(b []byte) uint64 { return binary.LittleEndian.Uint64(b) }

func main() {
	url := flag.String("url", "", "IPSW URL")
	device := flag.String("device", "iPhone18,1", "device model")
	outDir := flag.String("out", ".", "output directory")
	verbose := flag.Bool("v", false, "verbose")
	slide := flag.Uint64("slide", 0, "add this slide to rebased and bound pointers")
	addStubs := flag.String("add-stubs", "", "file of hex page VAs to fetch and append to <out>/stubs.bin")
	flag.Parse()
	dylibs := flag.Args()
	if *url == "" || (*addStubs == "" && len(dylibs) == 0) {
		fmt.Fprintf(os.Stderr, "usage: xnu-dsc-helper -url <IPSW URL> [-out dir] [-add-stubs file] <dylib>...\n")
		os.Exit(2)
	}
	if err := os.MkdirAll(*outDir, 0o755); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}

	s, err := explore.Open(*url, explore.Options{})
	if err != nil {
		fmt.Fprintln(os.Stderr, "open:", err)
		os.Exit(1)
	}
	defer s.Close()
	report := func() {
		req, fetched, total, ok := s.Remote()
		if ok {
			fmt.Fprintf(os.Stderr, "remote: %d requests, %d bytes fetched of %d (%.3f%%)\n",
				req, fetched, total, 100*float64(fetched)/float64(total))
		}
	}

	dmgName, err := systemDMG(s, *device)
	if err != nil {
		fmt.Fprintln(os.Stderr, "system DMG:", err)
		report()
		os.Exit(1)
	}
	if *verbose {
		fmt.Fprintln(os.Stderr, "system DMG:", dmgName)
	}
	dmgEntry, err := findEntry(s, s.Root, filepath.Base(dmgName))
	if err != nil {
		fmt.Fprintln(os.Stderr, "find system DMG:", err)
		report()
		os.Exit(1)
	}
	en, err := s.Enter(s.Root, dmgEntry)
	if err != nil || en.Dir == nil {
		fmt.Fprintln(os.Stderr, "enter system DMG:", err)
		report()
		os.Exit(1)
	}
	folder, err := walk(s, en.Dir, "System", "Library", "Caches", "com.apple.dyld")
	if err != nil {
		fmt.Fprintln(os.Stderr, "cache folder:", err)
		report()
		os.Exit(1)
	}
	entries, err := s.List(folder)
	if err != nil {
		fmt.Fprintln(os.Stderr, "list cache folder:", err)
		report()
		os.Exit(1)
	}
	byName := make(map[string]explore.Entry, len(entries))
	for _, e := range entries {
		byName[e.Name] = e
	}
	mainEntry, ok := byName["dyld_shared_cache_arm64e"]
	if !ok {
		for _, e := range entries {
			if strings.HasPrefix(e.Name, "dyld_shared_cache_arm64e") && !strings.Contains(strings.TrimPrefix(e.Name, "dyld_shared_cache_arm64e"), ".") {
				mainEntry, ok = e, true
				break
			}
		}
	}
	if !ok {
		fmt.Fprintln(os.Stderr, "no main dyld_shared_cache_arm64e in folder")
		report()
		os.Exit(1)
	}
	if *verbose {
		fmt.Fprintf(os.Stderr, "cache folder: %d entries, primary %s\n", len(entries), mainEntry.Name)
	}
	primary, err := folder.Open(mainEntry)
	if err != nil {
		fmt.Fprintln(os.Stderr, "open primary:", err)
		report()
		os.Exit(1)
	}
	f, err := dyld.NewFileWithMembers(primary, primary.Size, mainEntry.Name, func(memberName string) (io.ReaderAt, int64, error) {
		e, ok := byName[memberName]
		if !ok {
			return nil, 0, fs.ErrNotExist
		}
		cc, err := folder.Open(e)
		if err != nil {
			return nil, 0, err
		}
		if *verbose {
			fmt.Fprintf(os.Stderr, "  open member %s\n", memberName)
		}
		return cc, cc.Size, nil
	})
	if err != nil {
		fmt.Fprintln(os.Stderr, "parse cache:", err)
		report()
		os.Exit(1)
	}
	fmt.Fprintf(os.Stderr, "cache parsed: %d images, %d subcaches\n", len(f.Images), len(f.SubCacheInfo))
	if *verbose {
		h := f.Headers[f.UUID]
		fmt.Fprintf(os.Stderr, "  header: format=%v patchInfoAddr=%#x patchInfoSize=%#x pblSet=%#x sharedRegionStart=%#x size=%#x\n",
			h.FormatVersion, h.PatchInfoAddr, h.PatchInfoSize, h.DylibsPblSetAddr, h.SharedRegionStart, h.SharedRegionSize)
		for _, n := range []string{"dyld_shared_cache_arm64e", "dyld_shared_cache_arm64e.86.dyldlinkedit", "dyld_shared_cache_arm64e.25.dylddata"} {
			if e, ok := byName[n]; ok {
				fmt.Fprintf(os.Stderr, "  %s size=%#x\n", n, e.Size)
			}
		}
	}
	if *addStubs != "" {
		if err := appendStubPages(f, *addStubs, filepath.Join(*outDir, "stubs.bin")); err != nil {
			fmt.Fprintln(os.Stderr, "add-stubs:", err)
			report()
			os.Exit(1)
		}
		report()
		return
	}
	ctx := newDSCCtx(f, *slide)
	// Expand the requested images to their transitive dependency closure so
	// every cache segment referenced by their code is mapped and patched.
	want := make(map[string]bool)
	queue := make([]string, 0, len(dylibs))
	var closure []string
	for _, name := range dylibs {
		img, err := f.Image(name)
		if err != nil {
			fmt.Fprintf(os.Stderr, "%s: %v\n", name, err)
			continue
		}
		if !want[img.Name] {
			want[img.Name] = true
			queue = append(queue, img.Name)
		}
	}
	for len(queue) > 0 {
		name := queue[0]
		queue = queue[1:]
		closure = append(closure, name)
		l, err := ctx.loadLayer(name)
		if err != nil {
			ctx.warn("dependency scan %s: %v", name, err)
			continue
		}
		for _, dep := range l.deps {
			di, err := f.Image(dep)
			if err != nil {
				continue
			}
			if !want[di.Name] {
				want[di.Name] = true
				queue = append(queue, di.Name)
			}
		}
	}
	if *verbose {
		fmt.Fprintf(os.Stderr, "closure: %d images\n", len(closure))
	}
	if err := loadPatchTable(ctx, closure); err != nil && *verbose {
		fmt.Fprintln(os.Stderr, "prebuilt patch table:", err)
	}
	rc := 0
	for _, name := range closure {
		image, err := f.Image(name)
		if err != nil {
			fmt.Fprintf(os.Stderr, "%s: %v\n", name, err)
			rc = 1
			continue
		}
		l, err := ctx.loadLayer(image.Name)
		if err != nil {
			fmt.Fprintf(os.Stderr, "%s: %v\n", image.Name, err)
			rc = 1
			continue
		}
		out := filepath.Join(*outDir, path.Base(image.Name))
		if err := minimalExport(ctx, l, out); err != nil {
			fmt.Fprintf(os.Stderr, "%s: export: %v\n", image.Name, err)
			rc = 1
			continue
		}
		fmt.Printf("%s -> %s\n", image.Name, out)
		report()
	}
	extractStubs(ctx)
	if err := writeGotPages(ctx, filepath.Join(*outDir, "gotpages.bin")); err != nil {
		fmt.Fprintf(os.Stderr, "gotpages: %v\n", err)
		rc = 1
	}
	if err := writeStubsPages(ctx, filepath.Join(*outDir, "stubs.bin")); err != nil {
		fmt.Fprintf(os.Stderr, "stubs: %v\n", err)
		rc = 1
	}
	if err := writeDataPages(ctx, filepath.Join(*outDir, "datapages.bin")); err != nil {
		fmt.Fprintf(os.Stderr, "datapages: %v\n", err)
		rc = 1
	}
	checkBranchTargets(ctx)
	report()
	if rc != 0 {
		os.Exit(1)
	}
}
