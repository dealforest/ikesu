package api

type WorkspaceDuplicateParams struct {
	WorkspaceID string `json:"workspace_id"`
	Focus       bool   `json:"focus"`
}
type WorkspaceSetSectionParams struct {
	WorkspaceID string `json:"workspace_id"`
	Section     string `json:"section"`
}
type WorkspaceReportMetadataParams struct {
	WorkspaceID string             `json:"workspace_id"`
	Source      string             `json:"source"`
	Tokens      map[string]*string `json:"tokens"`
	Seq         *uint64            `json:"seq,omitempty"`
	TTLms       *uint64            `json:"ttl_ms,omitempty"`
}

type SidebarPluginItem struct {
	File            string   `json:"file"`
	Title           string   `json:"title"`
	Position        string   `json:"position"`
	IntervalSeconds int64    `json:"interval_seconds"`
	Ran             bool     `json:"ran"`
	UpdatedAt       *string  `json:"updated_at"`
	Error           string   `json:"error"`
	Lines           []string `json:"lines"`
}

type SidebarListResult struct {
	Type    string              `json:"type"`
	Enabled bool                `json:"enabled"`
	Plugins []SidebarPluginItem `json:"plugins"`
}

// Bounds come from docs/ref/herdr-api-schema.json.
const (
	MetadataReportTokenLimit    = 16
	MetadataWorkspaceTokenLimit = 32
	MetadataTokenNameLimit      = 32
	MetadataTTLMax              = 86400000
)
