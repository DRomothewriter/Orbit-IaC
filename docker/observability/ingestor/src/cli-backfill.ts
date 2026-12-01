import { Pool } from 'pg';
import { backfillRepo } from './github-sync';

async function main() {
  const databaseUrl = process.env.DATABASE_URL;
  const owner = process.env.GITHUB_OWNER ?? 'DRomothewriter';
  const token = process.env.GITHUB_TOKEN ?? '';
  const repos = (process.env.GITHUB_REPOS ?? 'Orbit-Backend,Orbit-Frontend,Orbit-IaC')
    .split(',')
    .map((r) => r.trim())
    .filter(Boolean);
  const perPage = Number(process.env.BACKFILL_PER_REPO ?? 30);

  if (!databaseUrl || !token) {
    console.error('DATABASE_URL and GITHUB_TOKEN are required');
    process.exit(1);
  }

  const pool = new Pool({ connectionString: databaseUrl });
  try {
    for (const repo of repos) {
      const count = await backfillRepo(pool, { owner, token }, repo, perPage);
      console.log(`[Backfill] ${repo}: ingested ${count} workflow runs`);
    }
  } finally {
    await pool.end();
  }
}

main().catch((err) => {
  console.error('[Backfill] Fatal error:', err);
  process.exit(1);
});
