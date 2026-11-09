import 'dotenv/config';
import { z } from 'zod';

const bool = z
  .string()
  .optional()
  .transform((v) => v === 'true' || v === '1');
/** Like `bool`, but undefined when unset so a default can depend on other vars. */
const optionalBool = z
  .string()
  .optional()
  .transform((v) => (v === undefined || v === '' ? undefined : v === 'true' || v === '1'));
const optional = z
  .string()
  .optional()
  .transform((v) => (v && v.length > 0 ? v : undefined));

const EnvSchema = z.object({
  NODE_ENV: z.enum(['development', 'test', 'production']).default('development'),
  PORT: z.coerce.number().default(4000),
  DATABASE_URL: z.string().min(1),
  DIRECT_URL: optional,
  FRONTEND_ORIGIN: z.string().default('http://localhost:3000'),
  /** Origin the browser uses (frontend). OAuth redirect = PUBLIC_APP_URL + /api/auth/callback */
  PUBLIC_APP_URL: z.string().default('http://localhost:3000'),
  AUTH_SECRET: z.string().min(16),
  GOOGLE_CLIENT_ID: optional,
  GOOGLE_CLIENT_SECRET: optional,
  ONEMAP_EMAIL: optional,
  ONEMAP_PASSWORD: optional,
  S3_ENDPOINT: optional,
  S3_REGION: z.string().default('auto'),
  /** Private bucket: photos are read through presigned GETs from GET /media/photos/:id (no public URL). */
  S3_BUCKET: optional,
  S3_ACCESS_KEY_ID: optional,
  S3_SECRET_ACCESS_KEY: optional,
  ADMIN_EMAILS: z
    .string()
    .default('')
    .transform((v) =>
      v
        .split(',')
        .map((s) => s.trim().toLowerCase())
        .filter(Boolean),
    ),
  CRON_SECRET: optional,
  DEV_LOGIN_ENABLED: bool,
  /**
   * Serve Swagger UI at /docs and the spec at /openapi.json. Default: on outside production, off in
   * production (the box is public). `pnpm openapi` builds the spec file without this route.
   */
  API_DOCS: optionalBool,
  /**
   * Shared with the frontend. Vercel overwrites X-Forwarded-For on requests that arrive through
   * another proxy, and the Next /api rewrite is one, so the API would otherwise see one Vercel IP
   * for every phone. The frontend's proxy.ts sends `x-sgw-proxy-secret` and `x-sgw-client-ip`; when
   * the secret matches, that IP keys the rate limits (src/common/throttle.ts). Unset = headers ignored.
   */
  API_PROXY_SECRET: optional,
  /**
   * What sits in front of the API for direct (non-frontend-proxy) callers. `none` (default, Vercel):
   * the client IP comes from x-real-ip / x-forwarded-for, which Vercel's edge sets. `cloudflare`
   * (container behind a Cloudflare Tunnel): only `cf-connecting-ip` is trusted, since the other
   * headers are caller-settable there; without it the caller is 'unknown'. See src/common/throttle.ts.
   */
  TRUSTED_INGRESS: z.enum(['none', 'cloudflare']).default('none'),
  SENTRY_DSN: optional,
  /** PostHog project key (GROWTH.md 0.1). Unset = no server-side analytics. */
  POSTHOG_KEY: optional,
  POSTHOG_HOST: z.string().default('https://us.i.posthog.com'),
  /** Telegram bot (BOT.md). Unset = no bot and no webhook route. From BotFather. */
  TELEGRAM_BOT_TOKEN: optional,
  /** Random 32+ chars; Telegram sends it in X-Telegram-Bot-Api-Secret-Token on every webhook call. */
  TELEGRAM_WEBHOOK_SECRET: optional,
  /** Bot username without the @, e.g. shitgowherebot. Needed for t.me deep links and account linking. */
  TELEGRAM_BOT_USERNAME: optional,
  /** Channel for broadcasts (v1.5), e.g. @shitgowhere. */
  TELEGRAM_CHANNEL_ID: optional,
  /** Override the Bot API root (default https://api.telegram.org), for tests and local stubs. */
  TELEGRAM_API_ROOT: optional,
}).transform((e) => ({ ...e, API_DOCS: e.API_DOCS ?? e.NODE_ENV !== 'production' }));

export type Env = z.infer<typeof EnvSchema>;

function loadEnv(): Env {
  const parsed = EnvSchema.safeParse(process.env);
  if (!parsed.success) {
    const issues = parsed.error.issues
      .map((i) => `  ${i.path.join('.')}: ${i.message}`)
      .join('\n');
    throw new Error(`Invalid environment:\n${issues}`);
  }
  if (parsed.data.NODE_ENV === 'production' && parsed.data.DEV_LOGIN_ENABLED) {
    throw new Error('DEV_LOGIN_ENABLED must not be set in production');
  }
  return parsed.data;
}

export const env = loadEnv();
