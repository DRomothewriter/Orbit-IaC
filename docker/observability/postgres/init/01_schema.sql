-- ==============================================================================
-- ORBIT OBSERVABILITY - ESQUEMA RELACIONAL POSTGRESQL (FASE 1)
-- ==============================================================================

CREATE TABLE IF NOT EXISTS pipeline_runs (
    run_id          BIGINT PRIMARY KEY,
    repo            VARCHAR(100) NOT NULL,
    workflow_name   VARCHAR(200) NOT NULL,
    pipeline_key    VARCHAR(50)  NOT NULL, -- ci-dev | security-main | release | drift
    run_number      INTEGER      NOT NULL,
    event           VARCHAR(50)  NOT NULL,
    branch          VARCHAR(200) NOT NULL,
    pr_number       INTEGER      NULL,
    pr_url          TEXT         NULL,
    head_sha        VARCHAR(64)  NOT NULL,
    actor           VARCHAR(100) NOT NULL,
    status          VARCHAR(50)  NOT NULL,
    conclusion      VARCHAR(50)  NULL,
    started_at      TIMESTAMPTZ  NOT NULL,
    completed_at    TIMESTAMPTZ  NULL,
    duration_sec    INTEGER      NULL,
    html_url        TEXT         NOT NULL,
    updated_at      TIMESTAMPTZ  NOT NULL DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS idx_pipeline_runs_repo_pipeline ON pipeline_runs (repo, pipeline_key, started_at DESC);
CREATE INDEX IF NOT EXISTS idx_pipeline_runs_branch ON pipeline_runs (branch, started_at DESC);

CREATE TABLE IF NOT EXISTS pipeline_jobs (
    job_id              BIGINT PRIMARY KEY,
    run_id              BIGINT       NOT NULL REFERENCES pipeline_runs(run_id) ON DELETE CASCADE,
    job_name            VARCHAR(200) NOT NULL,
    job_key             VARCHAR(100) NOT NULL,
    needs_jobs          TEXT[]       NOT NULL DEFAULT '{}',
    status              VARCHAR(50)  NOT NULL,
    conclusion          VARCHAR(50)  NULL,
    started_at          TIMESTAMPTZ  NULL,
    completed_at        TIMESTAMPTZ  NULL,
    duration_sec        INTEGER      NULL,
    failed_step_number  INTEGER      NULL,
    failed_step_name    VARCHAR(300) NULL,
    html_url            TEXT         NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_pipeline_jobs_run_id ON pipeline_jobs (run_id, started_at ASC);
CREATE INDEX IF NOT EXISTS idx_pipeline_jobs_conclusion ON pipeline_jobs (job_key, conclusion);

CREATE TABLE IF NOT EXISTS pipeline_steps (
    id              BIGSERIAL PRIMARY KEY,
    job_id          BIGINT       NOT NULL REFERENCES pipeline_jobs(job_id) ON DELETE CASCADE,
    step_number     INTEGER      NOT NULL,
    step_name       VARCHAR(300) NOT NULL,
    status          VARCHAR(50)  NOT NULL,
    conclusion      VARCHAR(50)  NULL,
    started_at      TIMESTAMPTZ  NULL,
    completed_at    TIMESTAMPTZ  NULL,
    duration_sec    INTEGER      NULL,
    UNIQUE (job_id, step_number)
);

CREATE TABLE IF NOT EXISTS pipeline_artifacts (
    artifact_id     BIGINT PRIMARY KEY,
    run_id          BIGINT       NOT NULL REFERENCES pipeline_runs(run_id) ON DELETE CASCADE,
    name            VARCHAR(255) NOT NULL,
    category        VARCHAR(50)  NOT NULL, -- coverage | sarif | sbom | dast | release | drift | plan | secrets | other
    size_bytes      BIGINT       NOT NULL DEFAULT 0,
    expired         BOOLEAN      NOT NULL DEFAULT FALSE,
    expires_at      TIMESTAMPTZ  NULL,
    github_url      TEXT         NOT NULL,
    api_download_url TEXT        NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_pipeline_artifacts_run_id ON pipeline_artifacts (run_id, category);

CREATE TABLE IF NOT EXISTS vulnerabilities (
    fingerprint_hash    VARCHAR(64)  PRIMARY KEY,
    repo                VARCHAR(100) NOT NULL,
    tool                VARCHAR(50)  NOT NULL, -- trufflehog | npm-audit | snyk-sca | snyk-code | snyk-container | snyk-iac | codeql | hadolint | grype | trivy | checkov | tflint | owasp-zap
    source_type         VARCHAR(30)  NOT NULL, -- SAST | SCA | DAST | IAC | CONTAINER | SECRET
    rule_id             VARCHAR(200) NOT NULL,
    cve_id              VARCHAR(100) NULL,
    package_name        VARCHAR(200) NULL,
    file_path           TEXT         NULL,
    line_number         INTEGER      NULL,
    severity            VARCHAR(20)  NOT NULL, -- CRITICAL | HIGH | MEDIUM | LOW | INFO
    title               TEXT         NOT NULL,
    status              VARCHAR(20)  NOT NULL DEFAULT 'OPEN', -- OPEN | FIXED | DISMISSED
    first_seen_at       TIMESTAMPTZ  NOT NULL,
    first_seen_run_id   BIGINT       NOT NULL,
    last_seen_at        TIMESTAMPTZ  NOT NULL,
    resolved_at         TIMESTAMPTZ  NULL,
    resolved_run_id     BIGINT       NULL,
    resolved_pr_number  INTEGER      NULL,
    resolved_pr_url     TEXT         NULL,
    mttr_seconds        INTEGER      NULL
);

CREATE INDEX IF NOT EXISTS idx_vuln_repo_status_sev ON vulnerabilities (repo, status, severity);
CREATE INDEX IF NOT EXISTS idx_vuln_tool_status ON vulnerabilities (tool, status);

CREATE TABLE IF NOT EXISTS vulnerability_occurrences (
    id                  BIGSERIAL PRIMARY KEY,
    fingerprint_hash    VARCHAR(64) NOT NULL REFERENCES vulnerabilities(fingerprint_hash) ON DELETE CASCADE,
    run_id              BIGINT      NOT NULL REFERENCES pipeline_runs(run_id) ON DELETE CASCADE,
    detected_at         TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    severity            VARCHAR(20) NOT NULL,
    UNIQUE (fingerprint_hash, run_id)
);
