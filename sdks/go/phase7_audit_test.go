package mpy6a

import (
	"fmt"
	"go/ast"
	"go/parser"
	"go/token"
	"io/fs"
	"path/filepath"
	"runtime"
	"sort"
	"strconv"
	"strings"
	"testing"
)

// TestSkipReasonsAudited is the Phase 7 meta-test for skips. Every direct
// t.Skip/t.Skipf inside an acceptance-tagged test function must use a non-empty
// string literal, cite the production source file that owns the missing
// mechanism, and name the remaining out-of-scope prerequisite from
// designs/integration-testing-followups.md: replica catch-up through
// OP_DELIVER_LOG with durable consensus recovery through IndexLogic.recover.
// Survivor-side isolation/capture and restart-self-isolation startup wiring are
// wired and must not appear as missing-mechanism skips. Helper functions may
// forward a dynamic reason; only an empty literal or a reason-less SkipNow is
// rejected there, so helper skips are not false positives. Non-acceptance unit
// tests still reject empty literal reasons but do not need production source
// references.
func TestSkipReasonsAudited(t *testing.T) {
	_, file, _, ok := runtime.Caller(0)
	if !ok {
		t.Fatal("skip audit: cannot resolve test source directory")
	}
	moduleDir := filepath.Dir(file)

	var files []string
	err := filepath.WalkDir(moduleDir, func(path string, d fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		if d.IsDir() {
			name := d.Name()
			if path != moduleDir && (strings.HasPrefix(name, ".") || name == "testdata") {
				return filepath.SkipDir
			}
			return nil
		}
		if strings.HasSuffix(d.Name(), "_test.go") {
			files = append(files, path)
		}
		return nil
	})
	if err != nil {
		t.Fatalf("skip audit: walk %s: %v", moduleDir, err)
	}
	sort.Strings(files)

	fset := token.NewFileSet()
	var findings []string
	audited := 0
	for _, path := range files {
		parsed, err := parser.ParseFile(fset, path, nil, parser.ParseComments)
		if err != nil {
			t.Fatalf("skip audit: parse %s: %v", path, err)
		}
		acceptanceFile := fileHasAcceptanceBuildTag(parsed)
		for _, decl := range parsed.Decls {
			fn, ok := decl.(*ast.FuncDecl)
			if !ok || fn.Body == nil {
				continue
			}
			isAcceptanceTest := acceptanceFile &&
				strings.HasPrefix(fn.Name.Name, "Test") &&
				testTakesTestingT(fn.Type)
			ast.Inspect(fn.Body, func(node ast.Node) bool {
				call, ok := node.(*ast.CallExpr)
				if !ok {
					return true
				}
				selector, ok := call.Fun.(*ast.SelectorExpr)
				if !ok {
					return true
				}
				name := selector.Sel.Name
				if name != "Skip" && name != "Skipf" && name != "SkipNow" {
					return true
				}
				pos := fset.Position(call.Pos()).String()
				if name == "SkipNow" {
					findings = append(findings, fmt.Sprintf(
						"%s: %s calls %s() with no reason", pos, fn.Name.Name, name,
					))
					return true
				}
				if len(call.Args) == 0 {
					findings = append(findings, fmt.Sprintf(
						"%s: %s calls %s with no reason argument", pos, fn.Name.Name, name,
					))
					return true
				}
				literal, ok := call.Args[0].(*ast.BasicLit)
				if !ok || literal.Kind != token.STRING {
					if isAcceptanceTest {
						findings = append(findings, fmt.Sprintf(
							"%s: %s calls %s with a non-constant reason; use a string literal so the audit can verify it",
							pos, fn.Name.Name, name,
						))
					}
					return true
				}
				reason, err := strconv.Unquote(literal.Value)
				if err != nil {
					findings = append(findings, fmt.Sprintf(
						"%s: %s has an invalid skip reason literal: %v", pos, fn.Name.Name, err,
					))
					return true
				}
				if strings.TrimSpace(reason) == "" {
					findings = append(findings, fmt.Sprintf(
						"%s: %s calls %s with an empty reason", pos, fn.Name.Name, name,
					))
					return true
				}
				if !isAcceptanceTest {
					return true
				}
				audited++
				if !strings.Contains(reason, "src/") || !strings.Contains(reason, ".zig") {
					findings = append(findings, fmt.Sprintf(
						"%s: %s skip reason does not cite a production source file: %q",
						pos, fn.Name.Name, reason,
					))
				}
				if !skipReasonNamesKnownMechanism(reason) {
					findings = append(findings, fmt.Sprintf(
						"%s: %s skip reason does not name a known missing production mechanism: %q",
						pos, fn.Name.Name, reason,
					))
				}
				return true
			})
		}
	}

	if len(findings) != 0 {
		t.Fatalf("skip reason audit failed:\n%s", strings.Join(findings, "\n"))
	}
	t.Logf("audited %d direct test skip reason(s) in %d test files", audited, len(files))
}

func fileHasAcceptanceBuildTag(file *ast.File) bool {
	for _, group := range file.Comments {
		if group.Pos() >= file.Package {
			continue
		}
		for _, comment := range group.List {
			text := comment.Text
			if strings.Contains(text, "go:build acceptance") ||
				strings.Contains(text, "+build acceptance") {
				return true
			}
		}
	}
	return false
}

func testTakesTestingT(ft *ast.FuncType) bool {
	if ft == nil || ft.Params == nil || len(ft.Params.List) == 0 {
		return false
	}
	star, ok := ft.Params.List[0].Type.(*ast.StarExpr)
	if !ok {
		return false
	}
	selector, ok := star.X.(*ast.SelectorExpr)
	if !ok {
		return false
	}
	ident, ok := selector.X.(*ast.Ident)
	return ok && ident.Name == "testing" && selector.Sel.Name == "T"
}

func skipReasonNamesKnownMechanism(reason string) bool {
	// Restart-self-isolation startup wiring is present; a skip that still
	// names it as the missing mechanism is stale and must be narrowed to the
	// remaining replica-catch-up prerequisite.
	if strings.Contains(reason, "beginRestart") || strings.Contains(reason, "restartIsolate") {
		return false
	}
	if strings.Contains(reason, "OP_DELIVER_LOG") &&
		(strings.Contains(reason, "durable consensus") || strings.Contains(reason, "catch-up")) {
		return true
	}
	for _, retired := range []string{
		"isolation_window_ms",
		"isolate/capture/capture_compensate/capture_finish",
	} {
		if strings.Contains(reason, retired) {
			return false
		}
	}
	return false
}
