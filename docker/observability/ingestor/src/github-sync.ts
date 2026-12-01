import AdmZip from 'adm-zip';
import { Pool } from 'pg';
import {
  classifyArtifactCategory,
  mapPipelineKey,
  NormalizedFinding,
  parseNpmAuditReport,
  parseSarifReport,
  parseTrufflehogReport,
  parseZapXmlReport,
  resolveJobDependencies,
  SourceType
} from './parsers';
import {
  assertSafeGitHubApiUrl,
  assertSafeGitHubSegment,
  assertSafeRunId,
  assertSafeSha,
  syncVulnerabilitiesForTool
} from './ingestor-core';

export interface GitHubSyncConfig {
  owner: string;
  token: string;
}

async function ghFetch(url: string, token: string): Promise<Response> {
  const safeUrl = assertSafeGitHubApiUrl(url);
  return fetch(safeUrl, {
    headers: {
      Accept: 'application/vnd.github+json',
      Authorization: `Bearer ${token}`,
      'X-GitHub-Api-Version': '2022-11-28',
      'User-Agent': 'orbit-observability-ingestor'
    }
  });
}

function diffSeconds(start?: string | null, end?: string | null): number | null {
  if (!start || !end) return null;
  return Math.max(0, Math.round((new Date(end).getTime() - new Date(start).getTime()) / 1000));
}

function inferSarifToolAndSource(fileName: string): { tool: string; sourceType: SourceType } {
  const lower = fileName.toLowerCase();
  if (lower.includes('snyk-code')) return { tool: 'snyk-code', sourceType: 'SAST' };
  if (lower.includes('snyk-container')) return { tool: 'snyk-container', sourceType: 'CONTAINER' };
  if (lower.includes('snyk-iac')) return { tool: 'snyk-iac', sourceType: 'IAC' };
  if (lower.includes('snyk-sca')) return { tool: 'snyk-sca', sourceType: 'SCA' };
  if (lower.includes('grype')) return { tool: 'grype', sourceType: 'CONTAINER' };
  if (lower.includes('hadolint')) return { tool: 'hadolint', sourceType: 'CONTAINER' };
  if (lower.includes('trivy')) return { tool: 'trivy', sourceType: 'IAC' };
  if (lower.includes('checkov')) return { tool: 'checkov', sourceType: 'IAC' };
  if (lower.includes('tflint')) return { tool: 'tflint', sourceType: 'IAC' };
  return { tool: 'sarif-generic', sourceType: 'SAST' };
}

export async function ingestWorkflowRun(
  pool: Pool,
  cfg: GitHubSyncConfig,
  repo: string,
  run: any
): Promise<void> {
  const safeOwner = assertSafeGitHubSegment(cfg.owner, 'owner');
  const safeRepo = assertSafeGitHubSegment(repo, 'repo');
  const safeRunId = assertSafeRunId(run.id);
  const pipelineKey = mapPipelineKey(run.path ?? '', run.name ?? '');
  const prFromRun = Array.isArray(run.pull_requests) && run.pull_requests.length > 0
    ? run.pull_requests[0]
    : null;

  let prNumber: number | null = prFromRun?.number ?? null;
  let prUrl: string | null = prNumber
    ? `https://github.com/${safeOwner}/${safeRepo}/pull/${prNumber}`
    : null;

  if (!prNumber && run.head_sha) {
    const safeHeadSha = assertSafeSha(String(run.head_sha));
    const prResp = await ghFetch(
      `https://api.github.com/repos/${safeOwner}/${safeRepo}/commits/${safeHeadSha}/pulls`,
      cfg.token
    );
    if (prResp.ok) {
      const prs = (await prResp.json()) as any[];
      if (Array.isArray(prs) && prs.length > 0) {
        prNumber = prs[0].number;
        prUrl = prs[0].html_url;
      }
    }
  }

  const durationSec = diffSeconds(run.run_started_at ?? run.created_at, run.updated_at);
  await pool.query(
    `INSERT INTO pipeline_runs (
      run_id, repo, workflow_name, pipeline_key, run_number, event, branch,
      pr_number, pr_url, head_sha, actor, status, conclusion,
      started_at, completed_at, duration_sec, html_url, updated_at
    ) VALUES ($1,$2,$3,$4,$5,$6,$7,$8,$9,$10,$11,$12,$13,$14,$15,$16,$17,NOW())
    ON CONFLICT (run_id) DO UPDATE SET
      status = EXCLUDED.status,
      conclusion = EXCLUDED.conclusion,
      completed_at = EXCLUDED.completed_at,
      duration_sec = EXCLUDED.duration_sec,
      pr_number = COALESCE(EXCLUDED.pr_number, pipeline_runs.pr_number),
      pr_url = COALESCE(EXCLUDED.pr_url, pipeline_runs.pr_url),
      updated_at = NOW()`,
    [
      run.id,
      repo,
      run.name ?? 'Workflow',
      pipelineKey,
      run.run_number,
      run.event ?? 'unknown',
      run.head_branch ?? 'unknown',
      prNumber,
      prUrl,
      run.head_sha ?? '',
      run.actor?.login ?? 'github-actions',
      run.status ?? 'completed',
      run.conclusion ?? null,
      run.run_started_at ?? run.created_at,
      run.status === 'completed' ? run.updated_at : null,
      durationSec,
      run.html_url
    ]
  );

  // Sync Jobs & Steps
  const jobsResp = await ghFetch(
    `https://api.github.com/repos/${safeOwner}/${safeRepo}/actions/runs/${safeRunId}/jobs?per_page=100`,
    cfg.token
  );
  if (jobsResp.ok) {
    const jobsPayload = (await jobsResp.json()) as { jobs?: any[] };
    for (const job of jobsPayload.jobs ?? []) {
      const steps = Array.isArray(job.steps) ? job.steps : [];
      const failedStep = steps.find((s: any) => s.conclusion === 'failure') ?? null;
      const needsJobs = resolveJobDependencies(repo, pipelineKey, job.name);
      const jobKey = String(job.name ?? 'job')
        .toLowerCase()
        .replace(/[^a-z0-9]+/g, '-');

      await pool.query(
        `INSERT INTO pipeline_jobs (
          job_id, run_id, job_name, job_key, needs_jobs, status, conclusion,
          started_at, completed_at, duration_sec, failed_step_number, failed_step_name, html_url
        ) VALUES ($1,$2,$3,$4,$5,$6,$7,$8,$9,$10,$11,$12,$13)
        ON CONFLICT (job_id) DO UPDATE SET
          status = EXCLUDED.status,
          conclusion = EXCLUDED.conclusion,
          completed_at = EXCLUDED.completed_at,
          duration_sec = EXCLUDED.duration_sec,
          failed_step_number = EXCLUDED.failed_step_number,
          failed_step_name = EXCLUDED.failed_step_name`,
        [
          job.id,
          run.id,
          job.name,
          jobKey,
          needsJobs,
          job.status,
          job.conclusion ?? null,
          job.started_at ?? null,
          job.completed_at ?? null,
          diffSeconds(job.started_at, job.completed_at),
          failedStep?.number ?? null,
          failedStep?.name ?? null,
          job.html_url
        ]
      );

      for (const s of steps) {
        await pool.query(
          `INSERT INTO pipeline_steps (
            job_id, step_number, step_name, status, conclusion, started_at, completed_at, duration_sec
          ) VALUES ($1,$2,$3,$4,$5,$6,$7,$8)
          ON CONFLICT (job_id, step_number) DO UPDATE SET
            status = EXCLUDED.status,
            conclusion = EXCLUDED.conclusion,
            completed_at = EXCLUDED.completed_at,
            duration_sec = EXCLUDED.duration_sec`,
          [
            job.id,
            s.number,
            s.name,
            s.status,
            s.conclusion ?? null,
            s.started_at ?? null,
            s.completed_at ?? null,
            diffSeconds(s.started_at, s.completed_at)
          ]
        );
      }
    }
  }

  // Sync Artifacts & Parse Security Reports
  const artifactsResp = await ghFetch(
    `https://api.github.com/repos/${safeOwner}/${safeRepo}/actions/runs/${safeRunId}/artifacts?per_page=100`,
    cfg.token
  );
  if (!artifactsResp.ok) return;

  const artifactsPayload = (await artifactsResp.json()) as { artifacts?: any[] };
  const findingsByTool = new Map<string, NormalizedFinding[]>();
  const addFindings = (tool: string, items: NormalizedFinding[]) => {
    const existing = findingsByTool.get(tool) ?? [];
    findingsByTool.set(tool, existing.concat(items));
  };

  for (const art of artifactsPayload.artifacts ?? []) {
    const category = classifyArtifactCategory(art.name);
    const githubUrl = `https://github.com/${cfg.owner}/${repo}/actions/runs/${run.id}/artifacts/${art.id}`;

    await pool.query(
      `INSERT INTO pipeline_artifacts (
        artifact_id, run_id, name, category, size_bytes, expired, expires_at, github_url, api_download_url
      ) VALUES ($1,$2,$3,$4,$5,$6,$7,$8,$9)
      ON CONFLICT (artifact_id) DO UPDATE SET
        expired = EXCLUDED.expired,
        expires_at = EXCLUDED.expires_at`,
      [
        art.id,
        run.id,
        art.name,
        category,
        art.size_in_bytes ?? 0,
        Boolean(art.expired),
        art.expires_at ?? null,
        githubUrl,
        art.archive_download_url
      ]
    );

    if (art.expired || !['sarif', 'sbom', 'dast', 'secrets'].includes(category)) {
      continue;
    }

    const zipResp = await ghFetch(art.archive_download_url, cfg.token);
    if (!zipResp.ok) continue;

    const buffer = Buffer.from(await zipResp.arrayBuffer());
    const zip = new AdmZip(buffer);
    for (const entry of zip.getEntries()) {
      if (entry.isDirectory) continue;
      const content = entry.getData().toString('utf8');
      const entryName = entry.entryName.toLowerCase();

      try {
        if (entryName.endsWith('.sarif')) {
          const { tool, sourceType } = inferSarifToolAndSource(entryName);
          addFindings(tool, parseSarifReport(JSON.parse(content), repo, tool, sourceType));
        } else if (entryName === 'npm-audit-report.json') {
          addFindings('npm-audit', parseNpmAuditReport(JSON.parse(content), repo));
        } else if (entryName === 'trufflehog-results.json') {
          addFindings('trufflehog', parseTrufflehogReport(JSON.parse(content), repo));
        } else if (entryName === 'zap-report.xml') {
          addFindings('owasp-zap', parseZapXmlReport(content, repo));
        }
      } catch (err) {
        console.error(`[Ingestor] Failed parsing artifact entry ${entry.entryName}:`, err);
      }
    }
  }

  const canResolve = run.head_branch === 'main' && run.status === 'completed';
  const detectedAt = new Date(run.updated_at ?? run.created_at ?? Date.now());
  for (const [tool, findings] of findingsByTool.entries()) {
    await syncVulnerabilitiesForTool(pool, {
      repo,
      tool,
      runId: run.id,
      detectedAt,
      canResolveOpenFindings: canResolve,
      resolvedPrNumber: prNumber,
      resolvedPrUrl: prUrl,
      findings
    });
  }
}

export async function backfillRepo(
  pool: Pool,
  cfg: GitHubSyncConfig,
  repo: string,
  perPage = 25
): Promise<number> {
  const safeOwner = assertSafeGitHubSegment(cfg.owner, 'owner');
  const safeRepo = assertSafeGitHubSegment(repo, 'repo');
  const safePerPage = assertSafeRunId(perPage);
  const resp = await ghFetch(
    `https://api.github.com/repos/${safeOwner}/${safeRepo}/actions/runs?per_page=${safePerPage}`,
    cfg.token
  );
  if (!resp.ok) {
    throw new Error(`GitHub backfill failed for ${repo}: ${resp.status}`);
  }
  const payload = (await resp.json()) as { workflow_runs?: any[] };
  const runs = (payload.workflow_runs ?? []).reverse();
  for (const run of runs) {
    await ingestWorkflowRun(pool, cfg, repo, run);
  }
  return runs.length;
}
