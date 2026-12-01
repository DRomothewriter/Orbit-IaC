import crypto from 'crypto';
import {
  assertSafeGitHubApiUrl,
  assertSafeGitHubSegment,
  assertSafeRunId,
  assertSafeSha,
  syncVulnerabilitiesForTool,
  verifyGitHubSignature
} from '../src/ingestor-core';
import { app } from '../src/index';
import { NormalizedFinding } from '../src/parsers';

describe('Orbit Observability Ingestor Core', () => {
  it('verifies valid GitHub HMAC-SHA256 webhook signatures and rejects invalid ones', () => {
    const secret = 'super-secret-hmac';
    const payload = Buffer.from(JSON.stringify({ action: 'completed' }), 'utf8');
    const validSig = 'sha256=' + crypto.createHmac('sha256', secret).update(payload).digest('hex');

    expect(verifyGitHubSignature(payload, validSig, secret)).toBe(true);
    expect(verifyGitHubSignature(payload, 'sha256=deadbeef', secret)).toBe(false);
    expect(verifyGitHubSignature(payload, undefined, secret)).toBe(false);
  });

  it('inserts new OPEN vulnerabilities and marks missing ones as FIXED with PR traceability', async () => {
    const executedQueries: Array<{ text: string; params: unknown[] }> = [];
    const mockClient = {
      query: jest.fn(async (text: string, params: unknown[] = []) => {
        executedQueries.push({ text, params });
        if (text.includes('SELECT fingerprint_hash FROM vulnerabilities')) {
          return {
            rows: [{ fingerprint_hash: 'old-fixed-hash' }]
          };
        }
        return { rows: [] };
      })
    };

    const currentFindings: NormalizedFinding[] = [
      {
        fingerprintHash: 'new-open-hash',
        repo: 'Orbit-Backend',
        tool: 'grype',
        sourceType: 'CONTAINER',
        ruleId: 'CVE-2025-0001',
        cveId: 'CVE-2025-0001',
        packageName: 'openssl',
        filePath: 'Dockerfile',
        lineNumber: null,
        severity: 'HIGH',
        title: 'OpenSSL buffer issue'
      }
    ];

    const result = await syncVulnerabilitiesForTool(mockClient as any, {
      repo: 'Orbit-Backend',
      tool: 'grype',
      runId: 9001,
      detectedAt: new Date('2026-11-30T20:00:00Z'),
      canResolveOpenFindings: true,
      resolvedPrNumber: 42,
      resolvedPrUrl: 'https://github.com/DRomothewriter/Orbit-Backend/pull/42',
      findings: currentFindings
    });

    expect(result.upsertedCount).toBe(1);
    expect(result.resolvedCount).toBe(1);

    const resolveCall = executedQueries.find((q) => q.text.includes("status = 'FIXED'"));
    expect(resolveCall).toBeDefined();
    expect(resolveCall?.params).toContain(42);
    expect(resolveCall?.params).toContain('https://github.com/DRomothewriter/Orbit-Backend/pull/42');
    expect(resolveCall?.params).toContain('old-fixed-hash');
  });

  it('validates GitHub owner/repo segments, commit SHAs, run IDs, and API URLs against traversal', () => {
    expect(assertSafeGitHubSegment('Orbit-IaC', 'repo')).toBe('Orbit-IaC');
    expect(() => assertSafeGitHubSegment('../etc/passwd', 'repo')).toThrow();
    expect(() => assertSafeGitHubSegment('Orbit-IaC?foo=bar', 'repo')).toThrow();
    expect(() => assertSafeGitHubSegment('', 'repo')).toThrow();

    const validSha = 'a1b2c3d4e5f60718293a4b5c6d7e8f9012345678';
    expect(assertSafeSha(validSha)).toBe(validSha);
    expect(() => assertSafeSha('../../../pulls')).toThrow();
    expect(() => assertSafeSha('not-a-sha')).toThrow();

    expect(assertSafeRunId(123456789)).toBe('123456789');
    expect(() => assertSafeRunId('123/../../other')).toThrow();
    expect(() => assertSafeRunId(-1)).toThrow();

    expect(
      assertSafeGitHubApiUrl('https://api.github.com/repos/DRomothewriter/Orbit-IaC/actions/runs')
    ).toBe('https://api.github.com/repos/DRomothewriter/Orbit-IaC/actions/runs');
    expect(() =>
      assertSafeGitHubApiUrl('https://evil.example.com/repos/DRomothewriter/Orbit-IaC')
    ).toThrow();
    expect(() =>
      assertSafeGitHubApiUrl('http://api.github.com/repos/DRomothewriter/Orbit-IaC')
    ).toThrow();
    expect(() =>
      assertSafeGitHubApiUrl('https://api.github.com/repos/DRomothewriter/../admin')
    ).toThrow();
  });

  it('disables X-Powered-By header on the Express app', () => {
    expect(app.get('x-powered-by')).toBe(false);
  });
});
