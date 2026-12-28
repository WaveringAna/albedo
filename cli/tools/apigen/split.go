package main

import (
	"bytes"
	"fmt"
	"go/ast"
	"go/format"
	"go/parser"
	"go/token"
	"maps"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
)

const (
	sectionCore            = "api.gen.go"
	sectionAuthSettings    = "api_auth_settings.gen.go"
	sectionSessions        = "api_sessions.gen.go"
	sectionSessionsRuntime = "api_sessions_runtime.gen.go"
	sectionSessionsHistory = "api_sessions_history.gen.go"
	sectionTransfers       = "api_transfers.gen.go"
	sectionProviders       = "api_providers.gen.go"
	sectionProxyResponses  = "api_proxy_responses.gen.go"
	sectionIntegrations    = "api_integrations.gen.go"
	sectionWorkflow        = "api_workflow.gen.go"
	sectionExtensions      = "api_extensions.gen.go"
)

var protocolSections = []string{
	sectionCore,
	sectionAuthSettings,
	sectionSessions,
	sectionSessionsRuntime,
	sectionSessionsHistory,
	sectionTransfers,
	sectionProviders,
	sectionProxyResponses,
	sectionIntegrations,
	sectionWorkflow,
	sectionExtensions,
}

var tagSections = map[string]string{
	"server":     sectionCore,
	"storage":    sectionCore,
	"terminals":  sectionCore,
	"auth":       sectionAuthSettings,
	"settings":   sectionAuthSettings,
	"transfers":  sectionTransfers,
	"workspaces": sectionTransfers,
	"hosts":      sectionTransfers,
	"links":      sectionTransfers,
	"models":     sectionProviders,
	"proxy":      sectionProviders,
	"usage":      sectionProviders,
	"discord":    sectionIntegrations,
	"webhooks":   sectionIntegrations,
	"photon":     sectionIntegrations,
	"honcho":     sectionIntegrations,
	"mail":       sectionWorkflow,
	"work":       sectionWorkflow,
	"schedule":   sectionWorkflow,
	"questions":  sectionWorkflow,
	"paperclips": sectionWorkflow,
	"personas":   sectionExtensions,
	"artifacts":  sectionExtensions,
	"skills":     sectionExtensions,
	"run":        sectionExtensions,
	"browser":    sectionExtensions,
	"ask":        sectionExtensions,
	"export":     sectionExtensions,
	"web-search": sectionExtensions,
}

var requestHelperFuncs = map[string]bool{
	"marshalJSONBody":   true,
	"parseOperationURL": true,
	"stylePathParam":    true,
	"appendStyledQuery": true,
}

var requestBodyTypeSuffixes = []string{
	"applicationmergepatchplusjsonrequestbody",
	"applicationmergepatchplusjsonbody",
	"octetstreamrequestbody",
	"octetstreambody",
	"formdatarequestbody",
	"formdatabody",
	"multipartrequestbody",
	"multipartbody",
	"jsonrequestbody",
	"textrequestbody",
	"params",
	"jsonbody",
	"textbody",
	"requestbody",
	"body",
}

type sectionIndex struct {
	opSections   map[string]string
	typeSections map[string]string
}

// buildSectionIndex maps operations and component types from the canonical
// OpenAPI document to coherent protocol file sections before projection mutates
// union schemas.
func buildSectionIndex(document map[string]any) sectionIndex {
	components := mapOrNil(document["components"])
	schemas := mapOrNil(components["schemas"])
	parameters := mapOrNil(components["parameters"])
	responses := mapOrNil(components["responses"])

	index := sectionIndex{
		opSections:   map[string]string{},
		typeSections: map[string]string{},
	}
	schemaRefs := map[string]map[string]bool{}
	collectOperationRefs(mapOrNil(document["paths"]), schemas, parameters, responses, index.opSections, schemaRefs)

	for name := range schemas {
		index.typeSections[normalizeSymbol(name)] = ownerSection(schemaRefs[name])
	}
	for name := range parameters {
		index.typeSections[normalizeSymbol(name)] = sectionCore
	}
	for name := range responses {
		index.typeSections[normalizeSymbol(name)] = sectionCore
	}
	return index
}

func collectOperationRefs(
	paths, schemas, parameters, responses map[string]any,
	opSections map[string]string,
	schemaRefs map[string]map[string]bool,
) {
	for _, path := range sortedMapKeys(paths) {
		item := mapOrNil(paths[path])
		for _, method := range []string{"get", "put", "post", "patch", "delete", "head", "options", "trace", "query", "connect"} {
			op := mapOrNil(item[method])
			if op == nil {
				continue
			}
			opID, _ := op["operationId"].(string)
			if opID == "" {
				continue
			}
			section := operationSection(firstTag(op), path)
			opSections[normalizeSymbol(opID)] = section

			visited := map[string]bool{}
			walkSchemaRefs(item["parameters"], schemas, parameters, responses, visited)
			walkSchemaRefs(op, schemas, parameters, responses, visited)
			for schemaName := range visited {
				if schemaRefs[schemaName] == nil {
					schemaRefs[schemaName] = map[string]bool{}
				}
				schemaRefs[schemaName][section] = true
			}
		}
	}
}

func walkSchemaRefs(node any, schemas, parameters, responses map[string]any, visited map[string]bool) {
	switch value := node.(type) {
	case []any:
		for _, child := range value {
			walkSchemaRefs(child, schemas, parameters, responses, visited)
		}
	case map[string]any:
		if ref, ok := value["$ref"].(string); ok {
			followComponentRef(ref, schemas, parameters, responses, visited)
		}
		for _, child := range value {
			walkSchemaRefs(child, schemas, parameters, responses, visited)
		}
	}
}

func followComponentRef(ref string, schemas, parameters, responses map[string]any, visited map[string]bool) {
	if name, ok := strings.CutPrefix(ref, "#/components/schemas/"); ok {
		if visited[name] {
			return
		}
		visited[name] = true
		if target, exists := schemas[name]; exists {
			walkSchemaRefs(target, schemas, parameters, responses, visited)
		}
		return
	}
	if name, ok := strings.CutPrefix(ref, "#/components/parameters/"); ok {
		if target, exists := parameters[name]; exists {
			walkSchemaRefs(target, schemas, parameters, responses, visited)
		}
		return
	}
	if name, ok := strings.CutPrefix(ref, "#/components/responses/"); ok {
		if target, exists := responses[name]; exists {
			walkSchemaRefs(target, schemas, parameters, responses, visited)
		}
	}
}

func ownerSection(sections map[string]bool) string {
	switch len(sections) {
	case 0:
		// Unreferenced component schemas are the WebSocket /events stream frames.
		return sectionSessionsRuntime
	case 1:
		for section := range sections {
			return section
		}
	}
	if onlySessionSections(sections) {
		return sectionSessions
	}
	if onlyProxySections(sections) {
		return sectionProviders
	}
	return sectionCore
}

func onlyProxySections(sections map[string]bool) bool {
	for section := range sections {
		switch section {
		case sectionProviders, sectionProxyResponses:
		default:
			return false
		}
	}
	return true
}

func onlySessionSections(sections map[string]bool) bool {
	for section := range sections {
		switch section {
		case sectionSessions, sectionSessionsRuntime, sectionSessionsHistory:
		default:
			return false
		}
	}
	return true
}

func operationSection(tag, path string) string {
	if tag == "sessions" {
		return sessionOperationSection(path)
	}
	if tag == "proxy" {
		if strings.Contains(path, "/responses") || strings.Contains(path, "/messages") {
			return sectionProxyResponses
		}
		return sectionProviders
	}
	if section, ok := tagSections[tag]; ok {
		return section
	}
	if strings.HasPrefix(path, "/extensions/") {
		return sectionExtensions
	}
	return sectionCore
}

func sessionOperationSection(path string) string {
	if path == "/events" || strings.Contains(path, "/acp-") {
		return sectionSessionsRuntime
	}
	for _, segment := range []string{"/inputs", "/interrupt", "/kernel", "/shell-commands", "/side-questions"} {
		if strings.Contains(path, segment) {
			return sectionSessionsRuntime
		}
	}
	for _, segment := range []string{"/history", "/context", "/compactions", "/media", "/uploads", "/files", "/changes", "/catalog", "/requests", "/active-output"} {
		if strings.Contains(path, segment) {
			return sectionSessionsHistory
		}
	}
	return sectionSessions
}

func (idx sectionIndex) withPatchParents(patchParents map[string]string) sectionIndex {
	if len(patchParents) == 0 {
		return idx
	}
	typeSections := make(map[string]string, len(idx.typeSections)+len(patchParents))
	maps.Copy(typeSections, idx.typeSections)
	for child, parent := range patchParents {
		if section, ok := typeSections[normalizeSymbol(parent)]; ok {
			typeSections[normalizeSymbol(child)] = section
		} else {
			typeSections[normalizeSymbol(child)] = sectionCore
		}
	}
	return sectionIndex{opSections: idx.opSections, typeSections: typeSections}
}

// splitProtocolSource partitions the combined patched Go protocol source into
// coherent, deterministically ordered files under protocolDir.
func splitProtocolSource(protocolDir, source, version string, index sectionIndex) ([]generatedOutput, error) {
	fset := token.NewFileSet()
	file, err := parser.ParseFile(fset, sectionCore, source, parser.ParseComments)
	if err != nil {
		return nil, err
	}

	buckets := map[string][]ast.Decl{}
	for _, decl := range file.Decls {
		if isImportDecl(decl) {
			continue
		}
		section := classifyDecl(decl, index)
		buckets[section] = append(buckets[section], decl)
	}

	importByName := indexImports(file.Imports)
	outputs := make([]generatedOutput, 0, len(protocolSections))
	for _, section := range protocolSections {
		decls := buckets[section]
		if len(decls) == 0 {
			continue
		}
		rendered, err := renderSectionFile(fset, file, section, version, decls, importByName)
		if err != nil {
			return nil, fmt.Errorf("render %s: %w", section, err)
		}
		outputs = append(outputs, generatedOutput{
			path:    filepath.Join(protocolDir, section),
			content: rendered,
		})
	}
	return outputs, nil
}

func classifyDecl(decl ast.Decl, index sectionIndex) string {
	switch node := decl.(type) {
	case *ast.FuncDecl:
		if recv := receiverTypeName(node); recv != "" {
			return classifyTypeName(recv, index)
		}
		return classifyFuncDecl(node.Name.Name, index)
	case *ast.GenDecl:
		return classifyGenDecl(node, index)
	default:
		return sectionCore
	}
}

func receiverTypeName(decl *ast.FuncDecl) string {
	if decl.Recv == nil || len(decl.Recv.List) == 0 {
		return ""
	}
	expr := decl.Recv.List[0].Type
	if star, ok := expr.(*ast.StarExpr); ok {
		expr = star.X
	}
	if ident, ok := expr.(*ast.Ident); ok {
		return ident.Name
	}
	return ""
}

func classifyFuncDecl(name string, index sectionIndex) string {
	if requestHelperFuncs[name] {
		return sectionCore
	}
	opName, ok := extractRequestOpName(name)
	if !ok {
		return sectionCore
	}
	if section, found := index.opSections[normalizeSymbol(opName)]; found {
		return section
	}
	return sectionCore
}

func extractRequestOpName(funcName string) (string, bool) {
	rest, ok := strings.CutPrefix(funcName, "New")
	if !ok {
		return "", false
	}
	opName, ok := strings.CutSuffix(rest, "Request")
	if !ok || opName == "" {
		return "", false
	}
	return opName, true
}

func classifyGenDecl(decl *ast.GenDecl, index sectionIndex) string {
	if decl.Tok != token.TYPE || len(decl.Specs) == 0 {
		return sectionCore
	}
	spec, ok := decl.Specs[0].(*ast.TypeSpec)
	if !ok {
		return sectionCore
	}
	return classifyTypeName(spec.Name.Name, index)
}

func classifyTypeName(name string, index sectionIndex) string {
	normalized := normalizeSymbol(name)
	if section, found := index.typeSections[normalized]; found {
		return section
	}
	if parent, _, ok := strings.Cut(name, "_"); ok {
		if section, found := index.typeSections[normalizeSymbol(parent)]; found {
			return section
		}
	}
	for _, suffix := range requestBodyTypeSuffixes {
		if base, trimmed := strings.CutSuffix(normalized, suffix); trimmed {
			if section, found := index.opSections[base]; found {
				return section
			}
		}
	}
	return sectionCore
}

func renderSectionFile(
	fset *token.FileSet,
	original *ast.File,
	section, version string,
	decls []ast.Decl,
	importByName map[string]*ast.ImportSpec,
) (string, error) {
	var body bytes.Buffer
	sectionFile := &ast.File{
		Name:     ast.NewIdent(original.Name.Name),
		Decls:    decls,
		Comments: filterDeclComments(original.Comments, decls),
	}
	if err := format.Node(&body, fset, sectionFile); err != nil {
		return "", err
	}
	declsSource := strings.TrimPrefix(body.String(), "package "+original.Name.Name+"\n")

	var out bytes.Buffer
	if section == sectionCore {
		out.WriteString("// Package protocol provides primitives to interact with the openapi HTTP API.\n//\n")
		fmt.Fprintf(&out, "// Code generated by albedo/apigen version %s DO NOT EDIT.\n", version)
	} else {
		fmt.Fprintf(&out, "// Code generated by albedo/apigen version %s DO NOT EDIT.\n\n", version)
	}
	fmt.Fprintf(&out, "package %s\n\n", original.Name.Name)
	writeUsedImports(&out, usedImports(decls, importByName))
	out.WriteString(declsSource)

	formatted, err := format.Source(out.Bytes())
	if err != nil {
		return "", err
	}
	return string(formatted), nil
}

func filterDeclComments(comments []*ast.CommentGroup, decls []ast.Decl) []*ast.CommentGroup {
	type span struct {
		start, end token.Pos
	}
	spans := make([]span, 0, len(decls))
	for _, decl := range decls {
		start := decl.Pos()
		if doc := declDoc(decl); doc != nil && doc.Pos() < start {
			start = doc.Pos()
		}
		spans = append(spans, span{start: start, end: decl.End()})
	}
	var kept []*ast.CommentGroup
	for _, group := range comments {
		pos := group.Pos()
		for _, s := range spans {
			if pos >= s.start && group.End() <= s.end {
				kept = append(kept, group)
				break
			}
		}
	}
	return kept
}

func declDoc(decl ast.Decl) *ast.CommentGroup {
	switch node := decl.(type) {
	case *ast.FuncDecl:
		return node.Doc
	case *ast.GenDecl:
		return node.Doc
	default:
		return nil
	}
}

func indexImports(specs []*ast.ImportSpec) map[string]*ast.ImportSpec {
	byName := make(map[string]*ast.ImportSpec, len(specs))
	for _, spec := range specs {
		name := importLocalName(spec)
		if name != "" && name != "_" && name != "." {
			byName[name] = spec
		}
	}
	return byName
}

func importLocalName(spec *ast.ImportSpec) string {
	if spec.Name != nil {
		return spec.Name.Name
	}
	path, err := strconv.Unquote(spec.Path.Value)
	if err != nil {
		return ""
	}
	if idx := strings.LastIndex(path, "/"); idx >= 0 {
		return path[idx+1:]
	}
	return path
}

func usedImports(decls []ast.Decl, importByName map[string]*ast.ImportSpec) []*ast.ImportSpec {
	seen := map[string]bool{}
	var specs []*ast.ImportSpec
	for _, decl := range decls {
		ast.Inspect(decl, func(node ast.Node) bool {
			sel, ok := node.(*ast.SelectorExpr)
			if !ok {
				return true
			}
			ident, ok := sel.X.(*ast.Ident)
			if !ok || ident.Obj != nil {
				return true
			}
			spec, imported := importByName[ident.Name]
			if !imported || seen[spec.Path.Value] {
				return true
			}
			seen[spec.Path.Value] = true
			specs = append(specs, spec)
			return true
		})
	}
	return specs
}

func writeUsedImports(out *bytes.Buffer, specs []*ast.ImportSpec) {
	if len(specs) == 0 {
		return
	}
	var stdlib, thirdParty []*ast.ImportSpec
	for _, spec := range specs {
		path, _ := strconv.Unquote(spec.Path.Value)
		first, _, _ := strings.Cut(path, "/")
		if strings.Contains(first, ".") {
			thirdParty = append(thirdParty, spec)
		} else {
			stdlib = append(stdlib, spec)
		}
	}
	sortImportSpecs(stdlib)
	sortImportSpecs(thirdParty)

	out.WriteString("import (\n")
	for _, spec := range stdlib {
		writeImportSpec(out, spec)
	}
	if len(stdlib) > 0 && len(thirdParty) > 0 {
		out.WriteByte('\n')
	}
	for _, spec := range thirdParty {
		writeImportSpec(out, spec)
	}
	out.WriteString(")\n\n")
}

func sortImportSpecs(specs []*ast.ImportSpec) {
	slices.SortFunc(specs, func(a, b *ast.ImportSpec) int {
		return strings.Compare(a.Path.Value, b.Path.Value)
	})
}

func writeImportSpec(out *bytes.Buffer, spec *ast.ImportSpec) {
	if spec.Name != nil {
		fmt.Fprintf(out, "\t%s %s\n", spec.Name.Name, spec.Path.Value)
		return
	}
	fmt.Fprintf(out, "\t%s\n", spec.Path.Value)
}

func isImportDecl(decl ast.Decl) bool {
	gen, ok := decl.(*ast.GenDecl)
	return ok && gen.Tok == token.IMPORT
}

func firstTag(op map[string]any) string {
	tags, ok := op["tags"].([]any)
	if !ok || len(tags) == 0 {
		return ""
	}
	tag, _ := tags[0].(string)
	return tag
}

func mapOrNil(value any) map[string]any {
	m, _ := value.(map[string]any)
	return m
}

func normalizeSymbol(name string) string {
	var b strings.Builder
	b.Grow(len(name))
	for i := range len(name) {
		ch := name[i]
		if ch == '_' || ch == '-' {
			continue
		}
		if ch >= 'A' && ch <= 'Z' {
			ch += 'a' - 'A'
		}
		b.WriteByte(ch)
	}
	return b.String()
}

// pruneProtocolFiles removes, or in check mode reports, generated api_*.gen.go
// files in protocolDir that are no longer emitted.
func pruneProtocolFiles(protocolDir string, outputs []generatedOutput, check bool) error {
	wanted := make(map[string]bool, len(outputs))
	for _, output := range outputs {
		wanted[filepath.Clean(output.path)] = true
	}
	matches, err := filepath.Glob(filepath.Join(protocolDir, "api_*.gen.go"))
	if err != nil {
		return err
	}
	slices.Sort(matches)
	for _, path := range matches {
		if wanted[filepath.Clean(path)] {
			continue
		}
		if check {
			return fmt.Errorf("generated API is stale: %s is no longer generated", path)
		}
		if err := os.Remove(path); err != nil { //nolint:gosec // G703: path came from Glob of api_*.gen.go inside protocolDir
			return err
		}
	}
	return nil
}
