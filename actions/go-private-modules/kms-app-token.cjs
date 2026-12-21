// The KMS path of go-private-modules: mints a read token from a GitHub App
// whose private key is held in AWS KMS, with no stored secret at all.
//
// Why: an App key stored as a GitHub secret can be printed by any workflow
// of a repository that holds it, and then works forever, from anywhere.
// common-infrastructure (github-org-admin/go_modules_app.tf) imported each
// App's key into a KMS key that cannot export it, and gave each App a role
// that only its consumer repositories' jobs may assume and that may only
// sign. So a job here:
//   1. gets its GitHub OIDC token (needs id-token: write),
//   2. assumes the App's role with it (STS AssumeRoleWithWebIdentity),
//   3. has KMS sign the App's JWT (RS256),
//   4. trades the JWT for an installation token that reads only the
//      repositories this job needs, Contents: read, for an hour.
// A leaked token or JWT dies within the hour; the key never leaves KMS.
//
// Why plain fetch and a hand-written SigV4 signer, not the AWS SDK: this
// runs from github-script inside any job, often in a build container that
// has neither the AWS CLI nor node_modules, and KMS Sign is one request.
//
// Inputs (env):
//   KMS_APPS  lines "<repo> <client-id> <role-arn> <kms-key>": which App
//             reads which repository. <kms-key> is a key or alias ARN; its
//             region is used for STS and KMS.
//   REPOS     a,b: the repositories this job reads (app-token.sh repos).
//   OWNER     the repositories' owner.
// Output: tokens, lines "<a,b> <token>", one per App used. Each token is
// masked before it is set.

const crypto = require('node:crypto');

const ALGORITHM = 'RSASSA_PKCS1_V1_5_SHA_256';

function parseApps(text) {
  const apps = new Map();
  for (const raw of (text || '').split('\n')) {
    const line = raw.trim();
    if (!line || line.startsWith('#')) continue;
    const f = line.split(/\s+/);
    if (f.length !== 4) throw new Error(`kms-apps line "${line}": want "<repo> <client-id> <role-arn> <kms-key>"`);
    const [repo, clientId, roleArn, keyArn] = f;
    const region = keyArn.split(':')[3];
    if (!/^arn:aws:kms:[a-z0-9-]+:\d{12}:(key|alias)\//.test(keyArn)) throw new Error(`kms-apps: ${keyArn} is not a KMS key or alias ARN`);
    if (!/^arn:aws:iam::\d{12}:role\//.test(roleArn)) throw new Error(`kms-apps: ${roleArn} is not an IAM role ARN`);
    apps.set(repo, { clientId, roleArn, keyArn, region });
  }
  return apps;
}

// One group per App (client ID), in the order the repositories were named.
function groupRepos(repos, apps) {
  const groups = new Map();
  for (const repo of repos) {
    const app = apps.get(repo);
    if (!app) throw new Error(`no App in kms-apps reads ${repo}; add a line for it or take it out of GOPRIVATE`);
    if (!groups.has(app.clientId)) groups.set(app.clientId, { app, repos: [] });
    groups.get(app.clientId).repos.push(repo);
  }
  return [...groups.values()];
}

const hmac = (key, s) => crypto.createHmac('sha256', key).update(s).digest();
const sha256hex = (s) => crypto.createHash('sha256').update(s).digest('hex');

// AWS Signature Version 4 for a request to "/" with no query string, which
// is every request this file makes. Returns the headers to send.
function sigv4({ method, host, region, service, headers, body, creds, amzDate }) {
  const date = amzDate.slice(0, 8);
  const all = { ...headers, host, 'x-amz-date': amzDate };
  if (creds.sessionToken) all['x-amz-security-token'] = creds.sessionToken;
  const names = Object.keys(all).map((k) => k.toLowerCase()).sort();
  const lower = Object.fromEntries(Object.entries(all).map(([k, v]) => [k.toLowerCase(), String(v).trim()]));
  const canonicalHeaders = names.map((n) => `${n}:${lower[n]}\n`).join('');
  const signedHeaders = names.join(';');
  const canonical = [method, '/', '', canonicalHeaders, signedHeaders, sha256hex(body)].join('\n');
  const scope = `${date}/${region}/${service}/aws4_request`;
  const toSign = ['AWS4-HMAC-SHA256', amzDate, scope, sha256hex(canonical)].join('\n');
  let k = hmac(`AWS4${creds.secretAccessKey}`, date);
  for (const part of [region, service, 'aws4_request']) k = hmac(k, part);
  const signature = crypto.createHmac('sha256', k).update(toSign).digest('hex');
  const out = { ...all };
  delete out.host; // fetch sets it
  out.authorization = `AWS4-HMAC-SHA256 Credential=${creds.accessKeyId}/${scope}, SignedHeaders=${signedHeaders}, Signature=${signature}`;
  return out;
}

const b64url = (buf) => Buffer.from(buf).toString('base64').replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');

const xmlField = (xml, name) => {
  const m = xml.match(new RegExp(`<${name}>([^<]*)</${name}>`));
  return m ? m[1] : '';
};

const CONSUMERS_HINT = 'Is this repository among the App\'s consumers (common-infrastructure github-org-admin/go_modules_app.tf)?';

async function assumeRole({ fetch, region, roleArn, idToken, sessionName, hint = CONSUMERS_HINT }) {
  const body = new URLSearchParams({
    Action: 'AssumeRoleWithWebIdentity',
    Version: '2011-06-15',
    RoleArn: roleArn,
    RoleSessionName: sessionName,
    WebIdentityToken: idToken,
    // The shortest STS allows: the credentials only make one KMS call.
    DurationSeconds: '900',
  }).toString();
  const res = await fetch(`https://sts.${region}.amazonaws.com/`, {
    method: 'POST',
    headers: { 'content-type': 'application/x-www-form-urlencoded' },
    body,
  });
  const text = await res.text();
  if (!res.ok) {
    const why = xmlField(text, 'Message') || `HTTP ${res.status}`;
    throw new Error(`assume ${roleArn}: ${why}. ${hint}`);
  }
  const creds = {
    accessKeyId: xmlField(text, 'AccessKeyId'),
    secretAccessKey: xmlField(text, 'SecretAccessKey'),
    sessionToken: xmlField(text, 'SessionToken'),
  };
  if (!creds.accessKeyId || !creds.secretAccessKey || !creds.sessionToken) throw new Error(`assume ${roleArn}: no credentials in the STS response`);
  return creds;
}

async function kmsSign({ fetch, region, keyArn, creds, message, amzDate }) {
  const host = `kms.${region}.amazonaws.com`;
  const body = JSON.stringify({
    KeyId: keyArn,
    Message: Buffer.from(message).toString('base64'),
    MessageType: 'RAW',
    SigningAlgorithm: ALGORITHM,
  });
  const headers = sigv4({
    method: 'POST',
    host,
    region,
    service: 'kms',
    headers: { 'content-type': 'application/x-amz-json-1.1', 'x-amz-target': 'TrentService.Sign' },
    body,
    creds,
    amzDate,
  });
  const res = await fetch(`https://${host}/`, { method: 'POST', headers, body });
  const data = await res.json().catch(() => ({}));
  if (!res.ok || !data.Signature) throw new Error(`KMS sign with ${keyArn}: ${data.message || data.Message || data.__type || `HTTP ${res.status}`}`);
  return Buffer.from(data.Signature, 'base64');
}

async function github({ fetch, api, method, path, auth, body }) {
  const res = await fetch(`${api}${path}`, {
    method,
    headers: {
      accept: 'application/vnd.github+json',
      authorization: `Bearer ${auth}`,
      'x-github-api-version': '2022-11-28',
      'user-agent': 'luthersystems-go-private-modules',
      ...(body ? { 'content-type': 'application/json' } : {}),
    },
    body: body ? JSON.stringify(body) : undefined,
  });
  const data = await res.json().catch(() => ({}));
  if (!res.ok) throw new Error(`GitHub ${method} ${path}: ${data.message || `HTTP ${res.status}`}`);
  return data;
}

// permissions is what the token may do; go-private-modules asks for
// Contents: read only. The shared release-tag workflow also mints through
// here (mintToken below), for Contents: write on the calling repository.
async function mintOne({ core, fetch, now, api, owner, app, repos, sessionName, permissions = { contents: 'read' }, hint }) {
  const idToken = await core.getIDToken('sts.amazonaws.com');
  const creds = await assumeRole({ fetch, region: app.region, roleArn: app.roleArn, idToken, sessionName, hint });

  const t = Math.floor(now() / 1000);
  // iat a minute back for clock drift, and exp under GitHub's 10-minute
  // limit; the JWT is used at once and only twice.
  const input = `${b64url(JSON.stringify({ alg: 'RS256', typ: 'JWT' }))}.${b64url(JSON.stringify({ iat: t - 60, exp: t + 540, iss: app.clientId }))}`;
  const amzDate = new Date(now()).toISOString().replace(/[-:]/g, '').replace(/\.\d{3}/, '');
  const sig = await kmsSign({ fetch, region: app.region, keyArn: app.keyArn, creds, message: input, amzDate });
  const jwt = `${input}.${b64url(sig)}`;
  core.setSecret(jwt);

  // Every repository an App reads is in one installation (one owner), so
  // the first one finds it.
  let inst;
  try {
    inst = await github({ fetch, api, method: 'GET', path: `/repos/${owner}/${repos[0]}/installation`, auth: jwt });
  } catch (e) {
    throw new Error(`${e.message} (is App ${app.clientId} installed on ${owner}/${repos[0]}?)`);
  }
  const tok = await github({
    fetch,
    api,
    method: 'POST',
    path: `/app/installations/${inst.id}/access_tokens`,
    auth: jwt,
    body: { repositories: repos, permissions },
  });
  if (!tok.token) throw new Error(`GitHub gave no token for ${repos.join(',')}`);
  core.setSecret(tok.token);
  return tok.token;
}

module.exports = async ({ core, fetch = globalThis.fetch, now = Date.now, env = process.env }) => {
  try {
    const owner = env.OWNER;
    if (!owner) throw new Error('OWNER is not set');
    const repos = (env.REPOS || '').split(',').map((s) => s.trim()).filter(Boolean);
    if (repos.length === 0) throw new Error('REPOS names no repository');
    const groups = groupRepos(repos, parseApps(env.KMS_APPS));
    const api = env.GITHUB_API_URL || 'https://api.github.com';
    // Shows in CloudTrail, so a signature can be traced to its run.
    const sessionName = `go-modules-${env.GITHUB_RUN_ID || 'local'}-${env.GITHUB_RUN_ATTEMPT || '1'}`.slice(0, 64);

    const lines = [];
    for (const g of groups) {
      const token = await mintOne({ core, fetch, now, api, owner, app: g.app, repos: g.repos, sessionName });
      lines.push(`${g.repos.join(',')} ${token}`);
      core.info(`minted a read token for ${g.repos.join(', ')} from App ${g.app.clientId}`);
    }
    core.setOutput('tokens', lines.join('\n'));
  } catch (e) {
    let msg = e.message;
    // getIDToken's own error does not say what to change.
    if (/ACTIONS_ID_TOKEN_REQUEST_URL|id-token/i.test(msg)) msg += ' (the job needs permissions: id-token: write)';
    core.setFailed(`go-private-modules: ${msg}`);
  }
};

// One token from one App, for the shared release-tag workflow, which needs
// a token that GitHub starts tag workflows for (a GITHUB_TOKEN tag starts
// none) and takes its App from fixed values, not a kms-apps list. Throws;
// the caller decides how to fail. The token is masked before it returns.
async function mintToken({ core, fetch = globalThis.fetch, now = Date.now, env = process.env, clientId, roleArn, keyArn, owner, repos, permissions, hint }) {
  const app = parseApps(`${repos[0]} ${clientId} ${roleArn} ${keyArn}`).get(repos[0]);
  const api = env.GITHUB_API_URL || 'https://api.github.com';
  const sessionName = `release-tag-${env.GITHUB_RUN_ID || 'local'}-${env.GITHUB_RUN_ATTEMPT || '1'}`.slice(0, 64);
  return mintOne({ core, fetch, now, api, owner, app, repos, sessionName, permissions, hint });
}

module.exports.mintToken = mintToken;
module.exports.parseApps = parseApps;
module.exports.groupRepos = groupRepos;
module.exports.sigv4 = sigv4;
