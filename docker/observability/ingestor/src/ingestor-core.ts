import crypto from 'crypto';
import { NormalizedFinding } from './parsers';

export interface DbClientLike {
  query(text: string, params?: unknown[]): Promise<{ rows: any[] }>;
}

export function verifyGitHubSignature(
  rawBody: Buffer,
  signatureHeader: string | undefined,
  secret: string
): boolean {
  if (!signatureHeader || !signatureHeader.startsWith('sha256=') || !secret) {
    return false;
  }
  const expected = 'sha256=' + crypto.createHmac('sha256', secret).update(rawBody).digest('hex');
  const sigBuf = Buffer.from(signatureHeader, 'utf8');
  const expBuf = Buffer.from(expected, 'utf8');
  if (sigBuf.length !== expBuf.length) {
    return false;
  }
  return crypto.timingSafeEqual(sigBuf, expBuf);
}

const GITHUB_SEGMENT_RE = /^[a-zA-Z0-9._-]+$/;
const GITHUB_SHA_RE = /^[0-9a-f]{40}$/i;
const POSITIVE_INT_RE = /^\d+$/;

export function assertSafeGitHubSegment(value: string, field: string): string {
  if (!value || value === '.' || value === '..' || !GITHUB_SEGMENT_RE.test(value)) {
    throw new Error(`Invalid GitHub ${field} segment`);
  }
  return encodeURIComponent(value);
}

export function assertSafeSha(value: string): string {
  if (!GITHUB_SHA_RE.test(value)) {
    throw new Error('Invalid GitHub commit SHA');
  }
  return encodeURIComponent(value.toLowerCase());
}

export function assertSafeRunId(value: number | string): number {
  const str = String(value);
  const num = Number(str);
  if (!POSITIVE_INT_RE.test(str) || !Number.isSafeInteger(num) || num <= 0) {
    throw new Error('Invalid GitHub workflow run ID');
  }
  return num;
}

export function assertSafeGitHubApiUrl(rawUrl: string): string {
  if (rawUrl.includes('..')) {
    throw new Error('Path traversal is not allowed in GitHub API URL');
  }
  const parsed = new URL(rawUrl);
  if (parsed.protocol !== 'https:' || parsed.hostname !== 'api.github.com') {
    throw new Error('Disallowed GitHub API URL origin');
  }
  return parsed.toString();
}

export interface SyncVulnerabilitiesInput {
  repo: string;
  tool: string;
  runId: number;
  detectedAt: Date;
  canResolveOpenFindings: boolean;
  resolvedPrNumber: number | null;
  resolvedPrUrl: string | null;
  findings: NormalizedFinding[];
}

export async function syncVulnerabilitiesForTool(
  client: DbClientLike,
  input: SyncVulnerabilitiesInput
): Promise<{ upsertedCount: number; resolvedCount: number }> {
  const currentHashes = new Set<string>();

  for (const f of input.findings) {
    currentHashes.add(f.fingerprintHash);
    await client.query(
      `INSERT INTO vulnerabilities (
        fingerprint_hash, repo, tool, source_type, rule_id, cve_id, package_name,
        file_path, line_number, severity, title, status,
        first_seen_at, first_seen_run_id, last_seen_at
      ) VALUES ($1,$2,$3,$4,$5,$6,$7,$8,$9,$10,$11,'OPEN',$12,$13,$12)
      ON CONFLICT (fingerprint_hash) DO UPDATE SET
        severity = EXCLUDED.severity,
        title = EXCLUDED.title,
        last_seen_at = EXCLUDED.last_seen_at,
        status = 'OPEN',
        resolved_at = NULL,
        resolved_run_id = NULL,
        resolved_pr_number = NULL,
        resolved_pr_url = NULL,
        mttr_seconds = NULL`,
      [
        f.fingerprintHash,
        f.repo,
        f.tool,
        f.sourceType,
        f.ruleId,
        f.cveId,
        f.packageName,
        f.filePath,
        f.lineNumber,
        f.severity,
        f.title,
        input.detectedAt,
        input.runId
      ]
    );

    await client.query(
      `INSERT INTO vulnerability_occurrences (fingerprint_hash, run_id, detected_at, severity)
       VALUES ($1, $2, $3, $4)
       ON CONFLICT (fingerprint_hash, run_id) DO NOTHING`,
      [f.fingerprintHash, input.runId, input.detectedAt, f.severity]
    );
  }

  let resolvedCount = 0;
  if (input.canResolveOpenFindings) {
    const openRows = await client.query(
      `SELECT fingerprint_hash FROM vulnerabilities WHERE repo = $1 AND tool = $2 AND status = 'OPEN'`,
      [input.repo, input.tool]
    );

    const toResolve = openRows.rows
      .map((r: { fingerprint_hash: string }) => r.fingerprint_hash)
      .filter((hash: string) => !currentHashes.has(hash));

    for (const hash of toResolve) {
      await client.query(
        `UPDATE vulnerabilities
         SET status = 'FIXED',
             resolved_at = $1,
             resolved_run_id = $2,
             resolved_pr_number = $3,
             resolved_pr_url = $4,
             mttr_seconds = GREATEST(0, EXTRACT(EPOCH FROM ($1 - first_seen_at))::INTEGER)
         WHERE fingerprint_hash = $5`,
        [
          input.detectedAt,
          input.runId,
          input.resolvedPrNumber,
          input.resolvedPrUrl,
          hash
        ]
      );
      resolvedCount++;
    }
  }

  return { upsertedCount: input.findings.length, resolvedCount };
}
