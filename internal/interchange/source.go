package interchange

import (
	"slices"
	"strings"

	"github.com/gbvillarinho/tavo/internal/model"
	"github.com/gbvillarinho/tavo/internal/storage"
)

// The kinds of export scope.
const (
	ScopeCollection   = "collection"
	ScopeFolder       = "folder"
	ScopeRequest      = "request"
	ScopeEnvironments = "environments"
)

// Scope is what is exported. Folder and request exports carry their ancestor chain and the collection's
// own settings as context, so the result opens as the same collection lineage.
type Scope struct {
	Kind string `json:"kind"`
	// ID is the folder or request.
	ID model.ID `json:"id"`
	// Environments are the ones to export, in order, for ScopeEnvironments.
	Environments []model.ID `json:"environments,omitempty"`
}

func (s Scope) includesCollectionContent() bool { return s.Kind != ScopeEnvironments }

// The modes of Inclusion.
const (
	IncludeAll  = "all"
	IncludeNone = "none"
	IncludeOnly = "only"
)

// Inclusion says which environments go with a collection, folder or request export. A nil Inclusion means
// all of them for a whole collection and none for a subset.
type Inclusion struct {
	Mode string     `json:"mode"`
	IDs  []model.ID `json:"ids,omitempty"`
}

// ExportErrorKind classifies export failures.
type ExportErrorKind string

const (
	ExportUnreadable ExportErrorKind = "unreadableSource"
	// ExportNotFound: a selected folder, request or environment is not part of the collection.
	ExportNotFound ExportErrorKind = "notFound"
	// ExportChanged: something selected changed, appeared or disappeared since it was captured.
	ExportChanged ExportErrorKind = "sourceChanged"
	// ExportBlocked: findings block this export as requested (fatal, or not acknowledged).
	ExportBlocked     ExportErrorKind = "blocked"
	ExportDestination ExportErrorKind = "destination"
	ExportWrite       ExportErrorKind = "writeFailed"
	ExportCancelled   ExportErrorKind = "cancelled"
)

type ExportError struct {
	Kind     ExportErrorKind
	Reason   string
	Findings []Finding
}

func (e *ExportError) Error() string {
	switch e.Kind {
	case ExportChanged:
		return "The collection changed while it was being exported: " + e.Reason + " Try again."
	case ExportBlocked:
		return "Export was stopped: " + summarize(e.Findings)
	case ExportWrite:
		return "The export could not be written: " + e.Reason
	case ExportCancelled:
		return "Export was cancelled. Nothing was written."
	}
	return e.Reason
}

func summarize(findings []Finding) string {
	parts := make([]string, len(findings))
	for i, f := range findings {
		parts[i] = f.Entity.Label() + ": " + f.Message
	}
	return strings.Join(parts, " ")
}

func exportError(kind ExportErrorKind, reason string) error {
	return &ExportError{Kind: kind, Reason: reason}
}

// Source is the saved documents one export reads, captured from disk and not changed afterwards.
//
// Capture never opens a store, recovers a journal or writes anything. It reads the collection twice and
// requires both reads to agree, then records a signature of everything the selection depends on.
// Revalidate reads again before publication and refuses if the signature changed. Stable reads detect
// observable changes; they cannot prove that a writer which doesn't cooperate (Git, an editor) has
// finished a multi-file change.
type Source struct {
	Root      string
	Scope     Scope
	Inclusion Inclusion
	Manifest  model.CollectionManifest
	// Folders and Requests are the selected subtree plus, for folder and request exports, its ancestors.
	Folders  []storage.FolderEntry
	Requests []storage.RequestEntry
	// Environments are in the order they will be written.
	Environments []storage.EnvironmentEntry
	// ContextFolders are ancestors included only so the selection keeps its place and settings.
	ContextFolders map[model.ID]bool
	// Findings are problems in the source that block every format.
	Findings []Finding

	signature []string
	snapshot  storage.Snapshot
}

// Capture reads the collection at root and resolves scope by shared id. journalDirectory is where the app
// records multi-file operations; a pending record for this collection blocks export until the app has
// recovered it.
func Capture(root string, scope Scope, environments *Inclusion, journalDirectory string) (*Source, error) {
	inclusion := Inclusion{Mode: IncludeNone}
	switch {
	case !scope.includesCollectionContent():
	case environments != nil:
		inclusion = *environments
	case scope.Kind == ScopeCollection:
		inclusion.Mode = IncludeAll
	}
	first, err := selectSource(root, scope, inclusion)
	if err != nil {
		return nil, err
	}
	second, err := selectSource(root, scope, inclusion)
	if err != nil {
		return nil, err
	}
	if !slices.Equal(first.signature, second.signature) {
		return nil, exportError(ExportChanged, "Files in the selection changed between two reads.")
	}
	if journalDirectory != "" && storage.HasInterruptedOperations(second.Root, journalDirectory) {
		second.Findings = append(second.Findings, Finding{
			Code: "interrupted-operation", Severity: Fatal, Entity: second.collectionEntity(),
			Message: "An operation on this collection was interrupted and has not been recovered.",
			Remedy:  "Open the collection in Tavo so it can finish or undo the operation, then export again.",
		})
	}
	return second, nil
}

// Revalidate fails unless a fresh read still has exactly the captured selection.
func (s *Source) Revalidate() error {
	fresh, err := selectSource(s.Root, s.Scope, s.Inclusion)
	if err != nil {
		return err
	}
	if !slices.Equal(fresh.signature, s.signature) {
		return exportError(ExportChanged, "Something in the selection was added, removed, moved or edited.")
	}
	return nil
}

func (s *Source) collectionEntity() Entity {
	return newEntity(KindCollection, s.Manifest.ID, s.Manifest.Name)
}

// children are the folders and requests directly inside folder that this export includes, in order.
func (s *Source) children(folder *model.ID) []storage.Node {
	included := map[model.ID]bool{}
	for _, f := range s.Folders {
		included[f.ID()] = true
	}
	for _, r := range s.Requests {
		included[r.ID()] = true
	}
	return slices.DeleteFunc(s.snapshot.Children(folder), func(n storage.Node) bool { return !included[n.ID()] })
}

func selectSource(root string, scope Scope, inclusion Inclusion) (*Source, error) {
	snapshot, _, err := storage.ReadSnapshot(root)
	if err != nil {
		return nil, exportError(ExportUnreadable, err.Error())
	}
	source := &Source{Root: snapshot.Root, Scope: scope, Inclusion: inclusion, Manifest: snapshot.Manifest,
		ContextFolders: map[model.ID]bool{}, snapshot: snapshot}
	collection := source.collectionEntity()

	folderIDs, requestIDs := map[model.ID]bool{}, map[model.ID]bool{}
	// subtree is the directory prefix whose every file belongs to the selection; whole means all of them.
	subtree, whole := "", false
	addAncestors := func(parent *model.ID) {
		for parent != nil && !source.ContextFolders[*parent] {
			source.ContextFolders[*parent] = true
			folderIDs[*parent] = true
			folder, _ := snapshot.Folder(*parent)
			parent = folder.Parent
		}
	}
	switch scope.Kind {
	case ScopeCollection:
		for _, f := range snapshot.Folders {
			folderIDs[f.ID()] = true
		}
		for _, r := range snapshot.Requests {
			requestIDs[r.ID()] = true
		}
		whole = true
	case ScopeFolder:
		folder, ok := snapshot.Folder(scope.ID)
		if !ok {
			return nil, exportError(ExportNotFound, "No folder with id "+scope.ID.String()+" in the collection.")
		}
		addAncestors(folder.Parent)
		nested := snapshot.FolderAndDescendants(scope.ID)
		for id := range nested {
			folderIDs[id] = true
		}
		for _, r := range snapshot.Requests {
			if r.Parent != nil && nested[*r.Parent] {
				requestIDs[r.ID()] = true
			}
		}
		subtree = folder.DirectoryPath() + "/"
	case ScopeRequest:
		request, ok := snapshot.Request(scope.ID)
		if !ok {
			return nil, exportError(ExportNotFound, "No request with id "+scope.ID.String()+" in the collection.")
		}
		addAncestors(request.Parent)
		requestIDs[scope.ID] = true
	case ScopeEnvironments:
	default:
		return nil, exportError(ExportNotFound, "Unknown export scope “"+scope.Kind+"”.")
	}

	chosen := inclusion.IDs
	if scope.Kind == ScopeEnvironments {
		chosen = scope.Environments
	}
	switch {
	case scope.Kind == ScopeEnvironments || inclusion.Mode == IncludeOnly:
		seen := map[model.ID]bool{}
		for _, id := range chosen {
			entry, ok := snapshot.Environment(id)
			if !ok {
				return nil, exportError(ExportNotFound, "No environment with id "+id.String()+" in the collection.")
			}
			if seen[id] {
				return nil, exportError(ExportNotFound, "An environment was selected more than once.")
			}
			seen[id] = true
			source.Environments = append(source.Environments, entry)
		}
	case inclusion.Mode == IncludeAll:
		source.Environments = snapshot.Environments
	}

	// Folders and requests in snapshot order, so the signature and the output are deterministic.
	for _, f := range snapshot.Folders {
		if folderIDs[f.ID()] {
			source.Folders = append(source.Folders, f)
		}
	}
	for _, r := range snapshot.Requests {
		if requestIDs[r.ID()] {
			source.Requests = append(source.Requests, r)
		}
	}

	check := func(restriction *storage.Restriction, entity Entity, path string) {
		if restriction == nil {
			return
		}
		switch restriction.Kind {
		case "unsupportedContent":
			source.Findings = append(source.Findings, Finding{
				Code: "unsupported-content", Severity: Fatal, Entity: entity, Field: path,
				Message: "It contains content this version of Tavo doesn't understand (" + strings.Join(restriction.Keys, ", ") + "), which export would drop.",
				Remedy:  "Update Tavo, or remove the unknown keys from " + path + ".",
			})
		case "duplicateID":
			source.Findings = append(source.Findings, Finding{
				Code: "duplicate-id", Severity: Fatal, Entity: entity, Field: path,
				Message: "Another file in the collection has the same id, so the export would be ambiguous.",
				Remedy:  "Give one of the copies a new id (for example with Duplicate) and delete the other.",
			})
		}
	}
	if scope.includesCollectionContent() {
		check(snapshot.ManifestRestriction, collection, storage.ManifestName)
	}
	for _, f := range source.Folders {
		check(f.Restriction, newEntity(KindFolder, f.ID(), f.Manifest.Name), f.RelativePath)
	}
	for _, r := range source.Requests {
		check(r.Restriction, newEntity(KindRequest, r.ID(), r.Document.Name), r.RelativePath)
	}
	for _, e := range source.Environments {
		check(e.Restriction, newEntity(KindEnvironment, e.ID(), e.Document.Name), e.RelativePath)
	}

	add := func(parts ...string) { source.signature = append(source.signature, strings.Join(parts, ":")) }
	add("manifest", string(snapshot.ManifestFingerprint))
	for _, f := range source.Folders {
		add("folder", f.ID().String(), parentLabel(f.Parent), f.RelativePath, string(f.Fingerprint))
	}
	for _, r := range source.Requests {
		add("request", r.ID().String(), parentLabel(r.Parent), r.RelativePath, string(r.Fingerprint))
	}
	for _, e := range source.Environments {
		add("environment", e.ID().String(), e.RelativePath, string(e.Fingerprint))
	}

	// A file that was skipped inside the selection would silently be missing from the export.
	for _, issue := range snapshot.Issues {
		inScope := whole || subtree != "" && strings.HasPrefix(issue.Path, subtree)
		if strings.HasPrefix(issue.Path, storage.EnvironmentsDirectory+"/") || issue.Path == storage.EnvironmentsDirectory {
			inScope = inclusion.Mode == IncludeAll && scope.includesCollectionContent()
		}
		if !inScope {
			continue
		}
		source.Findings = append(source.Findings, Finding{
			Code: "unreadable-file", Severity: Fatal, Entity: collection, Field: issue.Path,
			Message: "A file in the selection was not loaded: " + issue.Message,
			Remedy:  "Fix or remove " + issue.Path + ", or export a smaller selection.",
		})
		add("issue", issue.Path, issue.Message)
	}
	return source, nil
}

func parentLabel(parent *model.ID) string {
	if parent == nil {
		return "-"
	}
	return parent.String()
}
