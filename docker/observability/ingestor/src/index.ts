import express, { Request, Response } from 'express';
import { Pool } from 'pg';
import client from 'prom-client';
import { verifyGitHubSignature } from './ingestor-core';
import { backfillRepo, ingestWorkflowRun } from './github-sync';

const PORT = Number(process.env.PORT ?? 4000);
const DATABASE_URL = process.env.DATABASE_URL ?? '';
const GITHUB_OWNER = process.env.GITHUB_OWNER ?? 'DRomothewriter';
const GITHUB_REPOS = (process.env.GITHUB_REPOS ?? 'Orbit-Backend,Orbit-Frontend,Orbit-IaC')
  .split(',')
  .map((r) => r.trim())
  .filter(Boolean);
const GITHUB_TOKEN = process.env.GITHUB_TOKEN ?? '';
const GITHUB_WEBHOOK_SECRET = process.env.GITHUB_WEBHOOK_SECRET ?? '';
const RUN_RETENTION_DAYS = Number(process.env.RUN_RETENTION_DAYS ?? 90);

const pool = new Pool({ connectionString: DATABASE_URL });
const register = new client.Registry();
client.collectDefaultMetrics({ register });

const webhooksCounter = new client.Counter({
  name: 'orbit_ingestor_webhooks_total',
  help: 'Total GitHub webhooks processed by repo and event',
  labelNames: ['repo', 'event', 'status'],
  registers: [register]
});

const app = express();
app.disable('x-powered-by');
app.use(
  express.json({
    limit: '10mb',
    verify: (req: any, _res, buf) => {
      req.rawBody = buf;
    }
  })
);

app.get('/health', async (_req: Request, res: Response) => {
  try {
    await pool.query('SELECT 1');
    res.json({ status: 'ok', service: 'orbit-observability-ingestor' });
  } catch (err) {
    console.error('[Health] DB check failed:', err);
    res.status(503).json({ status: 'degraded' });
  }
});

app.get('/metrics', async (_req: Request, res: Response) => {
  res.set('Content-Type', register.contentType);
  res.end(await register.metrics());
});

app.post('/webhooks/github', async (req: Request, res: Response) => {
  const rawBody: Buffer = (req as any).rawBody ?? Buffer.from('');
  const signature = req.header('x-hub-signature-256');
  const event = req.header('x-github-event') ?? 'unknown';

  if (!verifyGitHubSignature(rawBody, signature, GITHUB_WEBHOOK_SECRET)) {
    webhooksCounter.inc({ repo: 'unknown', event, status: 'unauthorized' });
    res.status(401).json({ error: 'Invalid webhook signature' });
    return;
  }

  const repo = req.body?.repository?.name ?? 'unknown';
  if (!GITHUB_REPOS.includes(repo)) {
    webhooksCounter.inc({ repo: 'unknown', event, status: 'ignored' });
    res.status(202).json({ accepted: false, reason: 'Repository not in allowlist', event, repo });
    return;
  }

  res.status(202).json({ accepted: true, event, repo });

  if (event === 'workflow_run' && req.body?.workflow_run) {
    try {
      await ingestWorkflowRun(
        pool,
        { owner: GITHUB_OWNER, token: GITHUB_TOKEN },
        repo,
        req.body.workflow_run
      );
      webhooksCounter.inc({ repo, event, status: 'processed' });
    } catch (err) {
      console.error(`[Webhook] Error processing workflow_run for ${repo}:`, err);
      webhooksCounter.inc({ repo, event, status: 'error' });
    }
  }
});

async function purgeExpiredRuns(): Promise<void> {
  try {
    await pool.query(
      `DELETE FROM pipeline_runs WHERE started_at < NOW() - ($1 || ' days')::INTERVAL`,
      [RUN_RETENTION_DAYS]
    );
  } catch (err) {
    console.error('[Retention] Failed purging old pipeline runs:', err);
  }
}

if (require.main === module) {
  app.listen(PORT, () => {
    console.log(`[Orbit Ingestor] Listening on port ${PORT} for repos: ${GITHUB_REPOS.join(', ')}`);
    setInterval(purgeExpiredRuns, 24 * 60 * 60 * 1000);
  });
}

export { app, backfillRepo };
