// Tests actions/go-private-modules/kms-app-token.cjs against fake STS, KMS
// and GitHub endpoints.
//
// Why: this code holds the only path from a job to a token that reads a
// private repository, so the cases that matter are the ones that would give
// a job the wrong reach or a silent failure: a repository read with another
// App's token, a token asked for more than Contents: read, an unmasked
// token, and a request AWS would refuse because the SigV4 signature is off.
const assert = require('node:assert/strict');
const path = require('node:path');
const run = require(path.join(__dirname, '../../actions/go-private-modules/kms-app-token.cjs'));

const ACCOUNT = '637423319757';
const APPS = `
# repo client-id role-arn kms-key
license   Iv23license  arn:aws:iam::${ACCOUNT}:role/github-actions-go-modules-license   arn:aws:kms:us-west-2:${ACCOUNT}:alias/github-actions/go-modules-app/license
substrate Iv23substrate arn:aws:iam::${ACCOUNT}:role/github-actions-go-modules-substrate arn:aws:kms:us-west-2:${ACCOUNT}:alias/github-actions/go-modules-app/substrate
`;

function fakeCore() {
  const c = { secrets: [], outputs: {}, failed: null, logs: [] };
  c.getIDToken = async (aud) => {
    assert.equal(aud, 'sts.amazonaws.com');
    if (c.noIdToken) throw new Error('Unable to get ACTIONS_ID_TOKEN_REQUEST_URL env variable');
    return 'oidc-token';
  };
  c.setSecret = (s) => c.secrets.push(s);
  c.setOutput = (k, v) => { c.outputs[k] = v; };
  c.setFailed = (m) => { c.failed = m; };
  c.info = (m) => c.logs.push(m);
  return c;
}

const reply = (status, body, json = true) => ({
  ok: status < 300,
  status,
  text: async () => body,
  json: async () => (json ? JSON.parse(body) : Promise.reject(new Error('not json'))),
});

// A fake of the three services. sts: 'ok' or an HTTP status.
function fakeFetch({ sts = 'ok' } = {}) {
  const calls = [];
  const fetch = async (url, opts) => {
    calls.push({ url, ...opts });
    if (url.startsWith('https://sts.')) {
      if (sts !== 'ok') return reply(sts, '<ErrorResponse><Error><Message>Not authorized to perform sts:AssumeRoleWithWebIdentity</Message></Error></ErrorResponse>', false);
      const role = new URLSearchParams(opts.body).get('RoleArn').split('/').pop();
      return reply(200, `<AssumeRoleWithWebIdentityResponse><Credentials><AccessKeyId>AKID-${role}</AccessKeyId><SecretAccessKey>secret</SecretAccessKey><SessionToken>session-${role}</SessionToken></Credentials></AssumeRoleWithWebIdentityResponse>`, false);
    }
    if (url.startsWith('https://kms.')) {
      return reply(200, JSON.stringify({ Signature: Buffer.from(`sig-of-${JSON.parse(opts.body).KeyId.split('/').pop()}`).toString('base64') }));
    }
    const m = url.match(/\/repos\/luthersystems\/([^/]+)\/installation$/);
    // An App is installed on every repository but not-installed.
    if (m && m[1] !== 'not-installed') return reply(200, JSON.stringify({ id: m[1] === 'substrate' ? 22 : 11 }));
    const t = url.match(/\/app\/installations\/(\d+)\/access_tokens$/);
    if (t) return reply(201, JSON.stringify({ token: `ghs_tok${t[1]}` }));
    return reply(404, JSON.stringify({ message: 'Not Found' }));
  };
  return { fetch, calls };
}

const env = (repos) => ({ OWNER: 'luthersystems', REPOS: repos, KMS_APPS: APPS, GITHUB_RUN_ID: '42', GITHUB_API_URL: 'https://api.github.com' });
const NOW = () => Date.UTC(2026, 11, 21, 3, 14, 49);

(async () => {
  // SigV4: the same signature botocore's SigV4Auth gives this request.
  {
    const body = JSON.stringify({ KeyId: 'k', Message: 'aGk=', MessageType: 'RAW', SigningAlgorithm: 'RSASSA_PKCS1_V1_5_SHA_256' });
    const h = run.sigv4({
      method: 'POST', host: 'kms.us-west-2.amazonaws.com', region: 'us-west-2', service: 'kms',
      headers: { 'content-type': 'application/x-amz-json-1.1', 'x-amz-target': 'TrentService.Sign' }, body,
      creds: { accessKeyId: 'AKIDEXAMPLE', secretAccessKey: 'wJalrXUtnFEMI/K7MDENG+bPxRfiCYEXAMPLEKEY', sessionToken: 'SESSIONTOKEN' },
      amzDate: '20261221T031449Z',
    });
    assert.equal(h.authorization, 'AWS4-HMAC-SHA256 Credential=AKIDEXAMPLE/20261221/us-west-2/kms/aws4_request, SignedHeaders=content-type;host;x-amz-date;x-amz-security-token;x-amz-target, Signature=1a82d499116496d2d4a188986521a610686561d4bc10827cb5f24912ce4c659e');
    assert.equal(h['x-amz-security-token'], 'SESSIONTOKEN');
    assert.equal(h.host, undefined, 'fetch sets host');
    console.log('ok   kms: SigV4 matches botocore');
  }

  // Two Apps: each repository gets its own App's token, minted through its
  // own role and key, for Contents: read only.
  {
    const core = fakeCore();
    const f = fakeFetch();
    await run({ core, fetch: f.fetch, now: NOW, env: env('license,substrate') });
    assert.equal(core.failed, null, core.failed);
    assert.equal(core.outputs.tokens, 'license ghs_tok11\nsubstrate ghs_tok22');
    const sts = f.calls.filter((c) => c.url.startsWith('https://sts.'));
    assert.deepEqual(sts.map((c) => new URLSearchParams(c.body).get('RoleArn').split('/').pop()), ['github-actions-go-modules-license', 'github-actions-go-modules-substrate']);
    assert.equal(new URLSearchParams(sts[0].body).get('WebIdentityToken'), 'oidc-token');
    assert.equal(new URLSearchParams(sts[0].body).get('RoleSessionName'), 'go-modules-42-1');
    const kms = f.calls.filter((c) => c.url.startsWith('https://kms.'));
    assert.equal(kms.length, 2);
    const k0 = JSON.parse(kms[0].body);
    assert.equal(k0.KeyId, `arn:aws:kms:us-west-2:${ACCOUNT}:alias/github-actions/go-modules-app/license`);
    assert.equal(k0.MessageType, 'RAW');
    assert.equal(k0.SigningAlgorithm, 'RSASSA_PKCS1_V1_5_SHA_256');
    assert.equal(kms[0].headers['x-amz-security-token'], 'session-github-actions-go-modules-license', 'KMS is called with the role session');
    const [h, p] = Buffer.from(k0.Message, 'base64').toString().split('.');
    assert.deepEqual(JSON.parse(Buffer.from(h, 'base64url')), { alg: 'RS256', typ: 'JWT' });
    const payload = JSON.parse(Buffer.from(p, 'base64url'));
    const t = NOW() / 1000;
    assert.deepEqual(payload, { iat: t - 60, exp: t + 540, iss: 'Iv23license' });
    const inst = f.calls.find((c) => c.url.endsWith('/repos/luthersystems/license/installation'));
    assert.equal(inst.headers.authorization, `Bearer ${Buffer.from(k0.Message, 'base64').toString()}.${Buffer.from('sig-of-license').toString('base64url')}`);
    const posts = f.calls.filter((c) => c.url.endsWith('/access_tokens'));
    assert.deepEqual(posts.map((c) => JSON.parse(c.body)), [
      { repositories: ['license'], permissions: { contents: 'read' } },
      { repositories: ['substrate'], permissions: { contents: 'read' } },
    ]);
    for (const tok of ['ghs_tok11', 'ghs_tok22']) assert.ok(core.secrets.includes(tok), `${tok} masked`);
    assert.equal(core.secrets.filter((s) => s.split('.').length === 3).length, 2, 'both JWTs masked');
    assert.ok(!core.logs.join('\n').includes('ghs_'), 'no token in the log');
    console.log('ok   kms: two Apps, one token each, Contents: read');
  }

  // One App for two repositories: one token for both.
  {
    const apps = `${APPS}\nchainidentifier Iv23license arn:aws:iam::${ACCOUNT}:role/github-actions-go-modules-license arn:aws:kms:us-west-2:${ACCOUNT}:alias/github-actions/go-modules-app/license`;
    const core = fakeCore();
    const f = fakeFetch();
    await run({ core, fetch: f.fetch, now: NOW, env: { ...env('license,chainidentifier'), KMS_APPS: apps } });
    assert.equal(core.failed, null, core.failed);
    assert.equal(core.outputs.tokens, 'license,chainidentifier ghs_tok11');
    assert.equal(f.calls.filter((c) => c.url.startsWith('https://kms.')).length, 1);
    console.log('ok   kms: one App, one token for its repositories');
  }

  // Fail: a repository no App reads, before any request.
  {
    const core = fakeCore();
    const f = fakeFetch();
    await run({ core, fetch: f.fetch, now: NOW, env: env('license,secret-repo') });
    assert.match(core.failed, /no App in kms-apps reads secret-repo/);
    assert.equal(f.calls.length, 0);
    assert.equal(core.outputs.tokens, undefined);
    console.log('ok   kms: an unmapped repository fails before any request');
  }

  // Fail: STS refuses (a repository not among the App's consumers).
  {
    const core = fakeCore();
    await run({ core, fetch: fakeFetch({ sts: 403 }).fetch, now: NOW, env: env('substrate') });
    assert.match(core.failed, /Not authorized.*consumers/);
    console.log('ok   kms: STS refusal names the consumers list');
  }

  // Fail: no id-token: write.
  {
    const core = fakeCore();
    core.noIdToken = true;
    await run({ core, fetch: fakeFetch().fetch, now: NOW, env: env('license') });
    assert.match(core.failed, /id-token: write/);
    console.log('ok   kms: no OIDC token says to add id-token: write');
  }

  // Fail: malformed kms-apps lines.
  for (const [name, apps, want] of [
    ['three fields', 'license Iv23 arn:aws:iam::1:role/x', /want/],
    ['not a key ARN', `license Iv23 arn:aws:iam::${ACCOUNT}:role/x arn:aws:s3:::bucket`, /not a KMS key/],
    ['not a role ARN', `license Iv23 arn:aws:iam::${ACCOUNT}:user/x arn:aws:kms:us-west-2:${ACCOUNT}:key/abc`, /not an IAM role/],
  ]) {
    const core = fakeCore();
    await run({ core, fetch: fakeFetch().fetch, now: NOW, env: { ...env('license'), KMS_APPS: apps } });
    assert.match(core.failed || '', want, name);
    console.log(`ok   kms: bad kms-apps (${name}) fails`);
  }

  // mintToken, the release-tag path: one App from fixed values, the token
  // for the named repository with the permissions asked, masked, and a
  // session name that traces it to its run.
  const RELEASE = {
    clientId: 'Iv23release',
    roleArn: `arn:aws:iam::${ACCOUNT}:role/github-actions-release-tag-app`,
    keyArn: `arn:aws:kms:us-west-2:${ACCOUNT}:alias/github-actions/release-tag-app`,
    owner: 'luthersystems',
    hint: 'Is this a job on main?',
  };
  {
    const core = fakeCore();
    const f = fakeFetch();
    const tok = await run.mintToken({ core, fetch: f.fetch, now: NOW, env: env(''), ...RELEASE, repos: ['license'], permissions: { contents: 'write' } });
    assert.equal(tok, 'ghs_tok11');
    assert.ok(core.secrets.includes('ghs_tok11'), 'token masked');
    const sts = f.calls.find((c) => c.url.startsWith('https://sts.'));
    assert.equal(new URLSearchParams(sts.body).get('RoleArn'), RELEASE.roleArn);
    assert.equal(new URLSearchParams(sts.body).get('RoleSessionName'), 'release-tag-42-1');
    assert.equal(JSON.parse(f.calls.find((c) => c.url.startsWith('https://kms.')).body).KeyId, RELEASE.keyArn);
    const post = f.calls.find((c) => c.url.endsWith('/access_tokens'));
    assert.deepEqual(JSON.parse(post.body), { repositories: ['license'], permissions: { contents: 'write' } });
    console.log('ok   mintToken: one repository, the permissions asked, masked');
  }
  {
    await assert.rejects(
      run.mintToken({ core: fakeCore(), fetch: fakeFetch({ sts: 403 }).fetch, now: NOW, env: env(''), ...RELEASE, repos: ['license'], permissions: { contents: 'write' } }),
      /Not authorized.*Is this a job on main\?/,
    );
    console.log('ok   mintToken: STS refusal carries the caller\'s hint');
  }
  {
    await assert.rejects(
      run.mintToken({ core: fakeCore(), fetch: fakeFetch().fetch, now: NOW, env: env(''), ...RELEASE, repos: ['not-installed'], permissions: { contents: 'write' } }),
      /Not Found \(is App Iv23release installed on luthersystems\/not-installed/,
    );
    console.log('ok   mintToken: an App not installed on the repository says so');
  }
})().catch((e) => {
  console.error(`FAIL: ${e.message}`);
  process.exit(1);
});
