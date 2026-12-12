-- Additive schema-drift fixes for the governor database.
-- Safe to re-run; no destructive changes.

-- Vault audit and several event writers insert "payload"; the table only had "details".
ALTER TABLE orchestrator_events ADD COLUMN IF NOT EXISTS payload jsonb;

-- The projects API selects/inserts these; the table lacked both.
ALTER TABLE projects ADD COLUMN IF NOT EXISTS deploy_url text;
ALTER TABLE projects ADD COLUMN IF NOT EXISTS tech_stack text;

-- upsert_connector_usage / upsert_platform_usage use ON CONFLICT on these columns.
DO $$ BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'connector_usage_connector_id_key') THEN
    ALTER TABLE connector_usage ADD CONSTRAINT connector_usage_connector_id_key UNIQUE (connector_id);
  END IF;
END $$;

DO $$ BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'platform_usage_platform_id_key') THEN
    ALTER TABLE platform_usage ADD CONSTRAINT platform_usage_platform_id_key UNIQUE (platform_id);
  END IF;
END $$;

-- The dashboard queries this table; it did not exist.
CREATE TABLE IF NOT EXISTS code_graph_snapshots (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  project_id uuid NOT NULL,
  snapshot jsonb NOT NULL DEFAULT '{}'::jsonb,
  created_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS idx_code_graph_snapshots_project
  ON code_graph_snapshots(project_id, created_at DESC);

-- Restore the Sealed project tile on a fresh database.
INSERT INTO projects (slug, name, display_name, description, status,
                      github_owner, github_repo, repo_path, deploy_target,
                      deploy_url, tech_stack, theme, connected_services, model_keys)
SELECT 'sealed', 'sealed', 'Sealed', 'Music contract sealing', 'active',
       'VibesTribe', 'sealed', '/home/vibes/projects/sealed/repo', 'none',
       'https://sealed.icu', 'go+react', '{"primary_color":"#34d399"}'::jsonb,
       '[]'::jsonb, '[]'::jsonb
WHERE NOT EXISTS (SELECT 1 FROM projects WHERE slug = 'sealed');

-- Restore the VibePilot platform tile (the main dashboard) on a fresh database.
-- The overview special-cases slug = 'vibepilot'; without this row there is no way
-- to open the platform dashboard from the project hexes.
INSERT INTO projects (slug, name, display_name, description, status,
                      github_owner, github_repo, repo_path, deploy_target,
                      deploy_url, tech_stack, theme, connected_services, model_keys)
SELECT 'vibepilot', 'vibepilot', 'VibePilot', 'AI orchestration platform', 'active',
       'VibesTribe', 'VibePilot', '/home/vibes/vibepilot', 'none',
       'https://vibeflow-dashboard.vercel.app', 'go+react', '{"primary_color":"#67e8f9"}'::jsonb,
       '[]'::jsonb, '[]'::jsonb
WHERE NOT EXISTS (SELECT 1 FROM projects WHERE slug = 'vibepilot');
