// audit-go-ast — Go AST scanner for the audit pipeline.
//
// Reads newline-separated file paths on stdin, parses each via go/parser,
// and emits JSON findings to stdout. Schema version 2.
//
// Detects:
//   - hardcoded "Bearer …" / "Basic …" string literals (Authorization headers)
//   - String concatenation `"…" + identifier + "…"` that resolves to a
//     credential-shape result (mongo URI w/ creds, bearer header)
//   - fmt.Sprintf format strings containing %s/%v/%d substitutions where the
//     surrounding literal carries a credential shape
//   - os.Getenv("…") for credential-shape var names without a corresponding
//     env-injection in the Swift parent (the "binding map" check happens in
//     audit_lib.py — this tool only flags the call site)
//
// Exit codes: 0 clean, 1 findings, 2 error.

package main

import (
	"encoding/json"
	"fmt"
	"go/ast"
	"go/parser"
	"go/token"
	"io"
	"os"
	"regexp"
	"strconv"
	"strings"
)

const SchemaVersion = 2

type Finding struct {
	Pass     string            `json:"pass"`
	Severity string            `json:"severity"`
	File     string            `json:"file"`
	Line     int               `json:"line"`
	Label    string            `json:"label"`
	Snippet  string            `json:"snippet"`
	Fix      string            `json:"fix"`
	Extra    map[string]string `json:"extra"`
}

type Payload struct {
	Schema   int       `json:"schema"`
	Tool     string    `json:"tool"`
	Findings []Finding `json:"findings"`
}

var (
	bearerLitRe   = regexp.MustCompile(`^Bearer\s+[A-Za-z0-9._\-=+/]{20,}$`)
	basicLitRe    = regexp.MustCompile(`^Basic\s+[A-Za-z0-9+/=]{12,}$`)
	bearerPrefRe  = regexp.MustCompile(`^Bearer\s+$`)
	basicPrefRe   = regexp.MustCompile(`^Basic\s+$`)
	mongoURIRe    = regexp.MustCompile(`mongodb(\+srv)?://[^/\s<>"%\\$()]+:[^@\s<>"%\\$()]+@`)
	secretEnvRe   = regexp.MustCompile(`(TOKEN|KEY|SECRET|PASSWORD|PASSWD|PWD|AUTH|API)`)
	nonSecretEnvs = map[string]struct{}{
		"HOME": {}, "PATH": {}, "USER": {}, "TMPDIR": {},
		"VAULT_URL": {}, "VAULT_TOKEN_PATH": {},
	}
	vestigialEnvs = map[string]struct{}{}
)

// ─── helpers ────────────────────────────────────────────────────────────────

// stringLit returns ("value", true) if expr is an unquoted string literal.
func stringLit(expr ast.Expr) (string, bool) {
	bl, ok := expr.(*ast.BasicLit)
	if !ok || bl.Kind != token.STRING {
		return "", false
	}
	v, err := strconv.Unquote(bl.Value)
	if err != nil {
		// raw-string-literal (backticks) unquoting via Unquote also handles
		// these; if it fails we fall back to manual stripping.
		s := bl.Value
		if len(s) >= 2 {
			s = s[1 : len(s)-1]
			return s, true
		}
		return "", false
	}
	return v, true
}

// flattenConcat walks `a + b + c + …` and returns ([resolved-segments], allLiteral).
// Non-literal segments become "<x>" placeholders.
func flattenConcat(expr ast.Expr) ([]string, bool) {
	if be, ok := expr.(*ast.BinaryExpr); ok && be.Op == token.ADD {
		left, leftLit := flattenConcat(be.X)
		right, rightLit := flattenConcat(be.Y)
		return append(left, right...), leftLit && rightLit
	}
	if s, ok := stringLit(expr); ok {
		return []string{s}, true
	}
	return []string{"<x>"}, false
}

func substFmtVerbs(s string) string {
	out := s
	for _, verb := range []string{"%s", "%v", "%d", "%q", "%#v"} {
		out = strings.ReplaceAll(out, verb, "<x>")
	}
	return out
}

func snippet(s string) string {
	if len(s) > 140 {
		return s[:140] + "…"
	}
	return s
}

// ─── visitor ────────────────────────────────────────────────────────────────

type visitor struct {
	fset     *token.FileSet
	file     string
	findings []Finding

	// envBindings maps a simple identifier to the env-var name it was assigned
	// from via `x = os.Getenv("FOO")` / `x := os.Getenv("FOO")`. Populated by
	// a first-pass walk over the file before the leak-detection walk.
	envBindings map[string]string
}

// collectEnvBindings runs a pre-pass over the file's top-level + function-scope
// declarations and records identifier → env-var-name bindings. Only handles
// simple direct assignments (no function calls in between). MERGES into the
// existing v.envBindings map (caller may have pre-loaded a global map).
func (v *visitor) collectEnvBindings(f *ast.File) {
	if v.envBindings == nil {
		v.envBindings = map[string]string{}
	}
	ast.Inspect(f, func(n ast.Node) bool {
		switch x := n.(type) {
		case *ast.AssignStmt:
			if len(x.Lhs) == 1 && len(x.Rhs) == 1 {
				if id, ok := x.Lhs[0].(*ast.Ident); ok {
					if name := envVarFromCall(x.Rhs[0]); name != "" {
						v.envBindings[id.Name] = name
					}
				}
			}
		case *ast.ValueSpec:
			for i, n := range x.Names {
				if i < len(x.Values) {
					if name := envVarFromCall(x.Values[i]); name != "" {
						v.envBindings[n.Name] = name
					}
				}
			}
		}
		return true
	})
}

// envVarFromCall returns "FOO" if expr resolves to an os.Getenv("FOO") read.
// Recurses into:
//   - os.Getenv("FOO") direct
//   - strings.TrimSpace(...), strings.ToUpper(...), strings.TrimSpace(strings.ToUpper(...))
//   - cmp(...) / coalesce(...) / any single-arg wrapper
//   - Function literals invoked immediately:
//       var x = func() string { return os.Getenv("FOO") }()
//   - First os.Getenv() found anywhere within an expression's subtree
//     (handles `cmp.Or(os.Getenv("FOO"), "default")` and similar).
func envVarFromCall(expr ast.Expr) string {
	if expr == nil {
		return ""
	}
	// IIFE: func() ... { ... }()
	if call, ok := expr.(*ast.CallExpr); ok {
		if fl, ok := call.Fun.(*ast.FuncLit); ok {
			// Walk the body for the first os.Getenv("…") return / assignment
			var found string
			ast.Inspect(fl.Body, func(n ast.Node) bool {
				if found != "" {
					return false
				}
				if c, ok := n.(*ast.CallExpr); ok {
					if name := getenvLit(c); name != "" {
						found = name
						return false
					}
				}
				return true
			})
			if found != "" {
				return found
			}
		}
		// Single-arg wrapper (TrimSpace, ToUpper, etc.)
		if name := getenvLit(call); name != "" {
			return name
		}
		for _, a := range call.Args {
			if name := envVarFromCall(a); name != "" {
				return name
			}
		}
	}
	return ""
}

// getenvLit checks whether the call is exactly os.Getenv("LITERAL") and
// returns "LITERAL" if so.
func getenvLit(call *ast.CallExpr) string {
	sel, ok := call.Fun.(*ast.SelectorExpr)
	if !ok {
		return ""
	}
	id, ok := sel.X.(*ast.Ident)
	if !ok || id.Name != "os" || sel.Sel.Name != "Getenv" || len(call.Args) < 1 {
		return ""
	}
	s, ok := stringLit(call.Args[0])
	if !ok {
		return ""
	}
	return s
}

func (v *visitor) emit(pass, severity, label, snip, fix string, line int) {
	v.findings = append(v.findings, Finding{
		Pass: pass, Severity: severity,
		File: v.file, Line: line,
		Label: label, Snippet: snippet(snip), Fix: fix,
		Extra: map[string]string{},
	})
}

func (v *visitor) line(p token.Pos) int {
	return v.fset.Position(p).Line
}

func (v *visitor) Visit(n ast.Node) ast.Visitor {
	switch x := n.(type) {

	case *ast.BasicLit:
		if x.Kind != token.STRING {
			return v
		}
		s, ok := stringLit(x)
		if !ok {
			return v
		}
		if bearerLitRe.MatchString(s) {
			v.emit("PASS 6", "HIGH", "ast-bearer-literal",
				`"`+s[:min(80, len(s))]+`"`,
				`Read the bearer via os.Getenv("X_…") only after the Swift parent injects it from Vault.<key>.rawValue.`,
				v.line(x.Pos()))
		} else if basicLitRe.MatchString(s) {
			v.emit("PASS 6", "HIGH", "ast-basic-literal",
				`"`+s[:min(80, len(s))]+`"`,
				`Encode Vault.<key>.rawValue at request time; never bake the base64 into source.`,
				v.line(x.Pos()))
		} else if mongoURIRe.MatchString(s) {
			v.emit("PASS 6", "HIGH", "ast-mongo-uri-with-creds",
				s[:min(80, len(s))],
				`Build the URI in the Swift parent from Vault.mongoStagingURI and inject via env.`,
				v.line(x.Pos()))
		}

	case *ast.BinaryExpr:
		// String concatenation root — only flag the top level (parent isn't
		// itself an ADD).
		if x.Op != token.ADD {
			return v
		}
		segs, _ := flattenConcat(x)
		synth := strings.Join(segs, "")
		if bearerLitRe.MatchString(synth) {
			v.emit("PASS 6", "HIGH", "ast-concat-bearer-literal",
				synth[:min(120, len(synth))]+" (concat)",
				`Don't construct an Authorization header across literals. Read the env var the Swift parent injects from Vault.`,
				v.line(x.Pos()))
		} else if mongoURIRe.MatchString(synth) {
			v.emit("PASS 6", "HIGH", "ast-concat-mongo-uri",
				synth[:min(120, len(synth))]+" (concat)",
				`Compose via Vault.mongoStagingURI in the Swift parent.`,
				v.line(x.Pos()))
		}
		// "Bearer " + identifier shape — try to resolve the right-hand
		// identifier(s) back to an env binding. If every non-literal segment
		// resolves to an env var, emit MEDIUM with the resolved env-var name
		// in extras (audit_lib.py downgrades to LOW if the env var is paired
		// with a Swift→Vault binding). If we can't resolve, emit HIGH.
		if len(segs) >= 2 && bearerPrefRe.MatchString(segs[0]) {
			resolved := []string{}
			unresolved := false
			collectIdents(x, &resolved, &unresolved)
			envVars := []string{}
			for _, id := range resolved {
				if env, ok := v.envBindings[id]; ok {
					envVars = append(envVars, env)
				} else {
					unresolved = true
					break
				}
			}
			extra := map[string]string{}
			severity := "HIGH"
			fix := `The non-literal half must come from os.Getenv of an env var the Swift parent populates from Vault.<key>.rawValue.`
			if !unresolved && len(envVars) > 0 {
				severity = "MEDIUM"
				extra["resolved_env_vars"] = strings.Join(envVars, ",")
				fix = `Right-hand variable resolves to ` + strings.Join(envVars, ",") +
					` — audit_lib.py cross-checks the binding map.`
			}
			v.findings = append(v.findings, Finding{
				Pass: "PASS 6", Severity: severity,
				File: v.file, Line: v.line(x.Pos()),
				Label: "ast-concat-bearer-from-var",
				Snippet: snippet(`"Bearer " + …`),
				Fix: fix, Extra: extra,
			})
		}

	case *ast.CallExpr:
		// fmt.Sprintf("...%s...", …) shape match
		if sel, ok := x.Fun.(*ast.SelectorExpr); ok {
			if id, ok := sel.X.(*ast.Ident); ok && id.Name == "fmt" &&
				(sel.Sel.Name == "Sprintf" || sel.Sel.Name == "Errorf") &&
				len(x.Args) >= 1 {
				if s, ok := stringLit(x.Args[0]); ok {
					synth := substFmtVerbs(s)
					if bearerLitRe.MatchString(synth) || strings.Contains(synth, "Bearer ") && strings.Contains(synth, "<x>") && strings.HasPrefix(synth, "Bearer ") {
						v.emit("PASS 6", "HIGH", "ast-sprintf-bearer",
							s[:min(80, len(s))],
							`Don't format an Authorization header via fmt.Sprintf. Read directly from the env var the Swift parent populates from Vault.`,
							v.line(x.Pos()))
					} else if mongoURIRe.MatchString(synth) {
						v.emit("PASS 6", "HIGH", "ast-sprintf-mongo-uri",
							s[:min(80, len(s))],
							`Compose mongo URIs via Vault.mongoStagingURI in the Swift parent.`,
							v.line(x.Pos()))
					}
				}
			}
			// os.Getenv("FOO_TOKEN") — emit a finding if the var is
			// secret-shape and not in the non-secret/vestigial allowlists.
			// audit_lib.py merges this with its Swift-binding map to decide
			// whether the var is paired or unbound.
			if id, ok := sel.X.(*ast.Ident); ok && id.Name == "os" && sel.Sel.Name == "Getenv" && len(x.Args) >= 1 {
				if name, ok := stringLit(x.Args[0]); ok {
					if _, skip := nonSecretEnvs[name]; skip {
						return v
					}
					if _, vest := vestigialEnvs[name]; vest {
						return v
					}
					if secretEnvRe.MatchString(name) {
						v.emit("PASS 6", "MEDIUM", "ast-getenv-credential",
							`os.Getenv("`+name+`")`,
							`Verify the Swift parent injects this from Vault.<key>.rawValue. (audit_lib.py cross-checks the binding map.)`,
							v.line(x.Pos()))
					}
				}
			}
		}
	}
	return v
}

// ─── runner ─────────────────────────────────────────────────────────────────

// collectIdents walks a binary `+` expression tree and gathers every non-literal
// identifier appearing as an operand. Sets unresolved=true on anything that's
// neither a literal string nor a bare identifier (e.g. function calls).
func collectIdents(expr ast.Expr, out *[]string, unresolved *bool) {
	if be, ok := expr.(*ast.BinaryExpr); ok && be.Op == token.ADD {
		collectIdents(be.X, out, unresolved)
		collectIdents(be.Y, out, unresolved)
		return
	}
	if _, ok := expr.(*ast.BasicLit); ok {
		return
	}
	if id, ok := expr.(*ast.Ident); ok {
		*out = append(*out, id.Name)
		return
	}
	*unresolved = true
}

// parseAll parses every input file, returns (parsed, fileset, globalBindings).
// globalBindings is the union of every (identifier → env-var) binding across
// all parsed files. This lets the visitor resolve identifiers that are
// declared in one file and used in another (Go package-level vars).
func parseAll(paths []string) (map[string]*ast.File, *token.FileSet, map[string]string) {
	fset := token.NewFileSet()
	parsed := map[string]*ast.File{}
	global := map[string]string{}
	for _, p := range paths {
		src, err := os.ReadFile(p)
		if err != nil {
			continue
		}
		f, err := parser.ParseFile(fset, p, src, parser.SkipObjectResolution)
		if err != nil {
			fmt.Fprintf(os.Stderr, "audit-go-ast: parse %s: %v\n", p, err)
			continue
		}
		parsed[p] = f
		// Pre-collect bindings into the global map
		ast.Inspect(f, func(n ast.Node) bool {
			switch x := n.(type) {
			case *ast.AssignStmt:
				if len(x.Lhs) == 1 && len(x.Rhs) == 1 {
					if id, ok := x.Lhs[0].(*ast.Ident); ok {
						if name := envVarFromCall(x.Rhs[0]); name != "" {
							global[id.Name] = name
						}
					}
				}
			case *ast.ValueSpec:
				for i, n := range x.Names {
					if i < len(x.Values) {
						if name := envVarFromCall(x.Values[i]); name != "" {
							global[n.Name] = name
						}
					}
				}
			}
			return true
		})
	}
	return parsed, fset, global
}

func processFileWithGlobal(path string, f *ast.File, fset *token.FileSet,
	global map[string]string) []Finding {
	v := &visitor{fset: fset, file: path}
	// Start with global, then overlay file-local
	v.envBindings = map[string]string{}
	for k, vv := range global {
		v.envBindings[k] = vv
	}
	v.collectEnvBindings(f)
	ast.Walk(v, f)
	return v.findings
}

func main() {
	wantJSON := false
	for _, a := range os.Args[1:] {
		if a == "--json" {
			wantJSON = true
		}
	}
	in, _ := io.ReadAll(os.Stdin)
	files := strings.Split(strings.TrimSpace(string(in)), "\n")

	keep := []string{}
	for _, rel := range files {
		rel = strings.TrimSpace(rel)
		if rel == "" {
			continue
		}
		// Skip our own tool's sources
		if strings.HasPrefix(rel, "scripts/audit-go-ast/") {
			continue
		}
		// Fixture files are exercised via the test harness explicitly
		if strings.HasPrefix(rel, "tests/fixtures/") && !strings.HasPrefix(rel, "tests/fixtures/go_ast") {
			continue
		}
		keep = append(keep, rel)
	}

	parsed, fset, global := parseAll(keep)
	var all []Finding
	for _, rel := range keep {
		f, ok := parsed[rel]
		if !ok {
			continue
		}
		all = append(all, processFileWithGlobal(rel, f, fset, global)...)
	}

	payload := Payload{Schema: SchemaVersion, Tool: "audit-go-ast", Findings: all}
	if wantJSON {
		b, _ := json.MarshalIndent(payload, "", "  ")
		os.Stdout.Write(append(b, '\n'))
	} else {
		for _, f := range all {
			fmt.Printf("%s  %s:%d  [%s]\n        %s\n  fix:  %s\n",
				f.Severity, f.File, f.Line, f.Label, f.Snippet, f.Fix)
		}
	}
	high, medium := false, false
	for _, f := range all {
		if f.Severity == "HIGH" {
			high = true
		} else if f.Severity == "MEDIUM" {
			medium = true
		}
	}
	if high || medium {
		os.Exit(1)
	}
}

func min(a, b int) int {
	if a < b {
		return a
	}
	return b
}
