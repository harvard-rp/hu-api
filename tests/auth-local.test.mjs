import { execFileSync, spawn } from 'node:child_process';
import { randomUUID } from 'node:crypto';
import { once } from 'node:events';
import { createInterface } from 'node:readline';
import { setTimeout as delay } from 'node:timers/promises';
import process from 'node:process';

import { afterAll, beforeAll, expect, it, vi } from 'vitest';

import { createApp } from '../src/app';

const url = 'http://127.0.0.1:54321';
const app = createApp();

function fixture() {
  const authId = randomUUID();
  return {
    authId,
    playerId: randomUUID(),
    email: `hu005-${authId}@example.test`,
    password: randomUUID(),
    discordId: (
      BigInt(`0x${authId.replaceAll('-', '').slice(0, 15)}`) + 1n
    ).toString(),
  };
}

const actor = fixture();
const teacher = fixture();
const unlinked = fixture();
const newcomer = fixture();
const activeCharacter = randomUUID();
const suspendedCharacter = randomUUID();
const submittedCharacter = randomUUID();
const actorCharacter = randomUUID();

let publishableKey;
let actorToken;
let teacherToken;
let unlinkedToken;
let newcomerToken;
let seeded = false;

const psql = [
  'exec',
  '-i',
  '--user',
  'postgres',
  'supabase_db_hu-api',
  'psql',
  '-XqAt',
  '-v',
  'ON_ERROR_STOP=1',
  '-h',
  '/var/run/postgresql',
  '-U',
  'postgres',
  '-d',
  'postgres',
];

function sql(command) {
  try {
    return execFileSync('docker', psql, {
      input: command,
      stdio: ['pipe', 'pipe', 'pipe'],
      encoding: 'utf8',
      timeout: 15000,
    }).trim();
  } catch {
    throw new Error('Local Auth test database fixture query failed.');
  }
}

async function whileBlocked(lock, startRequest, beforeCommit) {
  const client = spawn('docker', psql, { stdio: ['pipe', 'pipe', 'ignore'] });
  const lines = createInterface({ input: client.stdout });
  const exited = once(client, 'close');
  let response;
  try {
    const line = once(lines, 'line');
    client.stdin.write(`begin; set idle_in_transaction_session_timeout = '12s';
      ${lock}; select pg_backend_pid();\n`);
    const pid = Number(
      await Promise.race([line.then(([value]) => value), exited.then(() => 0)]),
    );
    expect(pid).toBeGreaterThan(0);
    response = startRequest();
    const deadline = Date.now() + 3500;
    let blocked;
    do {
      blocked =
        sql(`select exists (select 1 from pg_stat_activity
        where wait_event_type = 'Lock' and ${pid} = any(pg_blocking_pids(pid)));`) ===
        't';
      if (!blocked) await delay(25);
    } while (!blocked && Date.now() < deadline);
    expect(blocked).toBe(true);
    client.stdin.end(`${beforeCommit}; commit;\n`);
    expect((await exited)[0]).toBe(0);
    return await response;
  } finally {
    lines.close();
    if (!client.stdin.writableEnded) client.stdin.end('rollback;\n');
    await Promise.allSettled([exited, response]);
  }
}

async function signIn({ email, password }) {
  const response = await globalThis.fetch(
    `${url}/auth/v1/token?grant_type=password`,
    {
      method: 'POST',
      headers: { apikey: publishableKey, 'Content-Type': 'application/json' },
      body: JSON.stringify({ email, password }),
      redirect: 'error',
      signal: globalThis.AbortSignal.timeout(10000),
    },
  );
  if (!response.ok)
    throw new Error(`Local Auth fixture sign-in failed (${response.status}).`);
  const result = await response.json();
  if (typeof result.access_token !== 'string')
    throw new Error('Local Auth did not issue an access token.');
  return result.access_token;
}

function api(path, token, method = 'GET', fields) {
  const init = {
    method,
    headers: {
      ...(token ? { Authorization: `Bearer ${token}` } : {}),
      ...(fields ? { 'Content-Type': 'application/json' } : {}),
    },
    body: fields ? JSON.stringify(fields) : undefined,
  };
  if (process.env.HU_TEST_WORKER === '1') {
    return globalThis.fetch('http://127.0.0.1:8787' + path, {
      ...init,
      signal: globalThis.AbortSignal.timeout(10000),
      redirect: 'error',
    });
  }
  return app.request(path, init, {
    SUPABASE_URL: url,
    SUPABASE_PUBLISHABLE_KEY: publishableKey,
  });
}

beforeAll(async () => {
  vi.spyOn(globalThis.console, 'info').mockImplementation(() => {});
  vi.spyOn(globalThis.console, 'error').mockImplementation(() => {});

  try {
    const endpoint = execFileSync(
      'docker',
      ['context', 'inspect', '--format', '{{.Endpoints.docker.Host}}'],
      { encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'], timeout: 5000 },
    ).trim();
    const localSocket = /^(unix|npipe):\/\//;
    if (
      !localSocket.test(endpoint) ||
      (process.env.DOCKER_HOST && !localSocket.test(process.env.DOCKER_HOST))
    ) {
      throw new Error('Expected a local Docker socket.');
    }
    const env = Object.fromEntries(
      Object.entries(process.env).filter(
        ([key]) => !key.startsWith('SUPABASE_'),
      ),
    );
    const status = JSON.parse(
      execFileSync('pnpm', ['exec', 'supabase', 'status', '--output', 'json'], {
        encoding: 'utf8',
        env,
        stdio: ['ignore', 'pipe', 'pipe'],
        timeout: 15000,
      }),
    );
    if (
      status.API_URL !== url ||
      !/^sb_publishable_[A-Za-z0-9_-]+$/.test(status.PUBLISHABLE_KEY ?? '')
    ) {
      throw new Error('Invalid local stack settings.');
    }
    publishableKey = status.PUBLISHABLE_KEY;
  } catch {
    throw new Error(
      'The Auth suite requires the local hu-api Supabase stack on 127.0.0.1:54321.',
    );
  }

  sql(`
    begin;
    insert into auth.users (
      instance_id, id, aud, role, email, encrypted_password, email_confirmed_at,
      confirmation_token, recovery_token, email_change, email_change_token_new, email_change_token_current,
      phone_change, phone_change_token, reauthentication_token, raw_app_meta_data, raw_user_meta_data,
      created_at, updated_at
    ) values ${[actor, teacher, unlinked, newcomer]
      .map(
        ({ authId, email, password }) =>
          `('00000000-0000-0000-0000-000000000000', '${authId}', 'authenticated', 'authenticated',
        '${email}', extensions.crypt('${password}', extensions.gen_salt('bf')), now(),
        '', '', '', '', '', '', '', '', '{"provider":"email","providers":["email"]}',
        '{"capabilities":["characters.review","boosts.manage"],"role":"service_role"}', now(), now())`,
      )
      .join(', ')};
    update recette.configuration set mode = 'staff';
    insert into recette.allowed_users (user_id) values ${[actor, teacher, unlinked, newcomer].map(({ authId }) => `('${authId}')`).join(', ')};
    insert into private.players (id, discord_id, auth_user_id) values
      ('${actor.playerId}', '${actor.discordId}', '${actor.authId}'),
      ('${teacher.playerId}', '${teacher.discordId}', '${teacher.authId}');
    insert into private.staff_actors (player_id) values ('${actor.playerId}');
    insert into private.staff_capabilities (staff_actor_id, capability) values ('${actor.playerId}', 'characters.review');
    insert into private.characters (id, player_id, kind, use_status) values
      ('${activeCharacter}', '${teacher.playerId}', 'teacher', 'active'),
      ('${suspendedCharacter}', '${teacher.playerId}', 'staff_member', 'suspended'),
      ('${submittedCharacter}', '${teacher.playerId}', 'student', 'active'),
      ('${actorCharacter}', '${actor.playerId}', 'citizen', 'active');
    insert into private.character_sheets (character_id, backstory) values
      ('${actorCharacter}', 'Synthetic confidential story');
    insert into private.character_reviews (character_id, player_id, reviewer_id, decision) values
      ('${activeCharacter}', '${teacher.playerId}', '${actor.playerId}', 'approved'),
      ('${suspendedCharacter}', '${teacher.playerId}', '${actor.playerId}', 'approved');
    update private.characters c set current_review_id = r.id, validation_status = 'approved'
      from private.character_reviews r where r.character_id = c.id
        and r.character_id in ('${activeCharacter}', '${suspendedCharacter}');
    update private.characters set validation_status = 'submitted' where id = '${submittedCharacter}';
    commit;
  `);
  seeded = true;

  [actorToken, teacherToken, unlinkedToken, newcomerToken] = await Promise.all([
    signIn(actor),
    signIn(teacher),
    signIn(unlinked),
    signIn(newcomer),
  ]);
}, 40000);

afterAll(() => {
  try {
    if (seeded)
      sql(`
      begin;
      delete from private.character_reopen_requests where player_id in ('${actor.playerId}', '${teacher.playerId}');
      delete from private.boost_confirmations where confirmed_by = '${actor.playerId}';
      update private.characters set current_review_id = null, house_review_id = null, house_id = null,
        validation_status = 'draft', archived_at = null
        where player_id in ('${actor.playerId}', '${teacher.playerId}');
      delete from private.character_reviews where reviewer_id = '${actor.playerId}';
      delete from private.character_sheets s using private.characters c
        where s.character_id = c.id and c.player_id in ('${actor.playerId}', '${teacher.playerId}');
      delete from public.character_profiles p using private.characters c
        where p.character_id = c.id and c.player_id in ('${actor.playerId}', '${teacher.playerId}');
      delete from private.characters where player_id in ('${actor.playerId}', '${teacher.playerId}');
      delete from private.staff_capabilities where staff_actor_id = '${actor.playerId}';
      delete from private.staff_actors where player_id = '${actor.playerId}';
      delete from private.players where id in ('${actor.playerId}', '${teacher.playerId}');
      delete from private.players where auth_user_id = '${newcomer.authId}';
      delete from auth.users where id in ('${actor.authId}', '${teacher.authId}', '${unlinked.authId}', '${newcomer.authId}');
      update recette.configuration set mode = 'closed';
      commit;
    `);
  } finally {
    vi.restoreAllMocks();
  }
});

it('enforces closed, read-only and nominative recette modes through HTTP and PostgREST', async () => {
  const create = () =>
    api('/api/v1/characters', teacherToken, 'POST', { kind: 'citizen' });
  const targets = [
    ['player_characters', { operation: 'create', fields: { kind: 'citizen' } }],
    ['player_characters', { operation: 'edit' }],
    ['player_characters', { operation: 'submit' }],
    ['staff_character_reviews', { operation: 'decide' }],
    ['character_reopening', { operation: 'request' }],
    ['character_reopening', { operation: 'resolve' }],
  ];
  try {
    for (const mode of ['closed', 'read_only']) {
      sql(`update recette.configuration set mode = '${mode}';`);
      expect((await create()).status).toBe(503);
      for (const [routine, args] of targets) {
        const response = await directCharacterRpc(routine, teacherToken, args);
        expect(await response.json()).toEqual({ status: 'unavailable' });
      }
      expect((await api('/api/v1/me', teacherToken)).status).toBe(200);
      expect((await api('/api/v1/characters', teacherToken)).status).toBe(
        mode === 'closed' ? 503 : 200,
      );
    }
    sql("update recette.configuration set mode = 'staff';");
    const revokedWhileWaiting = await whileBlocked(
      'do $$begin perform pg_advisory_xact_lock(982721, 901); end$$',
      create,
      `delete from recette.allowed_users where user_id = '${teacher.authId}'`,
    );
    expect(revokedWhileWaiting.status).toBe(403);
    expect((await api('/api/v1/characters', teacherToken)).status).toBe(403);
    expect((await create()).status).toBe(403);
    expect(
      await (
        await directCharacters(teacherToken, { operation: 'list' })
      ).json(),
    ).toEqual({ status: 'recette_forbidden' });
    expect((await api('/api/v1/me', teacherToken)).status).toBe(200);
    expect((await api('/api/v1/characters', actorToken)).status).toBe(200);
  } finally {
    sql(`update recette.configuration set mode = 'staff';
      insert into recette.allowed_users (user_id) values ('${teacher.authId}') on conflict do nothing;`);
  }
});

it('accepts real access tokens and isolates concurrent player contexts', async () => {
  const [own, other] = await Promise.all([
    api(
      `/api/v1/me?playerId=${actor.playerId}&characterId=${actorCharacter}`,
      teacherToken,
    ),
    api('/api/v1/me', actorToken),
  ]);
  expect(own.status).toBe(200);
  expect(other.status).toBe(200);
  expect(own.headers.get('Cache-Control')).toBe('no-store');
  expect(await own.json()).toEqual({
    playerId: teacher.playerId,
    capabilities: [],
    characters: expect.arrayContaining([
      {
        id: activeCharacter,
        validationStatus: 'approved',
        useStatus: 'active',
        canAccessCampus: true,
      },
      {
        id: suspendedCharacter,
        validationStatus: 'approved',
        useStatus: 'suspended',
        canAccessCampus: false,
      },
      {
        id: submittedCharacter,
        validationStatus: 'submitted',
        useStatus: 'active',
        canAccessCampus: false,
      },
    ]),
    canAccessCampus: true,
  });
  expect(await other.json()).toEqual({
    playerId: actor.playerId,
    capabilities: ['characters.review'],
    characters: [
      {
        id: actorCharacter,
        validationStatus: 'draft',
        useStatus: 'active',
        canAccessCampus: false,
      },
    ],
    canAccessCampus: false,
  });
});

it('rejects a modified signature and treats a real unlinked user as forbidden', async () => {
  const [header, payload, signature = ''] = teacherToken.split('.');
  const invalid = `${header}.${payload}.${signature[0] === 'A' ? 'B' : 'A'}${signature.slice(1)}`;
  expect((await api('/api/v1/me')).status).toBe(401);
  expect((await api('/api/v1/me', invalid)).status).toBe(401);
  expect((await api('/api/v1/me', unlinkedToken)).status).toBe(403);
});

it('enforces the same privacy rules for direct Data API requests', async () => {
  const rpc = '/rest/v1/rpc/current_player_context';
  const request = (path, token, body = {}) =>
    globalThis.fetch(`${url}${path}`, {
      method: path === rpc ? 'POST' : 'GET',
      headers: {
        apikey: publishableKey,
        'Content-Type': 'application/json',
        ...(token ? { Authorization: `Bearer ${token}` } : {}),
      },
      ...(path === rpc ? { body: JSON.stringify(body) } : {}),
      redirect: 'error',
      signal: globalThis.AbortSignal.timeout(10000),
    });

  const allowed = await request(rpc, teacherToken);
  expect(allowed.status).toBe(200);
  const payload = await allowed.json();
  expect(payload.playerId).toBe(teacher.playerId);
  expect(payload.capabilities).toEqual([]);
  expect(payload.characters.map(({ id }) => id)).not.toContain(actorCharacter);
  expect(payload.characters).toHaveLength(3);
  expect((await request(rpc)).ok).toBe(false);
  expect(
    (await request(rpc, teacherToken, { playerId: actor.playerId })).ok,
  ).toBe(false);
  expect(
    (await request('/rest/v1/character_sheets?select=*', teacherToken)).ok,
  ).toBe(false);
  expect(
    (await request('/rest/v1/character_profiles?select=*', teacherToken)).ok,
  ).toBe(false);
  const privateSchema = await globalThis.fetch(
    `${url}/rest/v1/character_sheets?select=*`,
    {
      headers: {
        apikey: publishableKey,
        Authorization: `Bearer ${teacherToken}`,
        'Accept-Profile': 'private',
      },
      redirect: 'error',
      signal: globalThis.AbortSignal.timeout(10000),
    },
  );
  expect(privateSchema.ok).toBe(false);
});

it('re-resolves grants with the same token after an operator revokes a capability', async () => {
  const prior = await api('/api/v1/me', actorToken);
  expect(await prior.json()).toMatchObject({
    capabilities: ['characters.review'],
  });
  sql(
    `delete from private.staff_capabilities where staff_actor_id = '${actor.playerId}';`,
  );
  const next = await api('/api/v1/me', actorToken);
  expect(next.status).toBe(200);
  expect(await next.json()).toMatchObject({ capabilities: [] });
});

it('rejects a still-signed token after the local Auth session is deleted', async () => {
  expect((await api('/api/v1/me', unlinkedToken)).status).toBe(403);
  sql(`delete from auth.sessions where user_id = '${unlinked.authId}';`);
  expect((await api('/api/v1/me', unlinkedToken)).status).toBe(401);
});

function addDiscordIdentity(user, discordId = user.discordId) {
  sql(`insert into auth.identities (id, user_id, provider, provider_id, identity_data, created_at, updated_at, last_sign_in_at)
    values (gen_random_uuid(), '${user.authId}', 'discord', '${discordId}',
      jsonb_build_object('sub', '${discordId}'::text, 'provider_id', '${discordId}'::text), now(), now(), now());`);
}

const bootstrapPath = '/api/v1/auth/bootstrap';
const directBootstrapPath = '/rest/v1/rpc/bootstrap_discord_player';

function directBootstrap(
  token,
  parameters = {},
  method = 'POST',
  schema = 'public',
) {
  return globalThis.fetch(`${url}${directBootstrapPath}`, {
    method,
    headers: {
      apikey: publishableKey,
      ...(token ? { Authorization: `Bearer ${token}` } : {}),
      ...(method === 'POST'
        ? { 'Content-Type': 'application/json', 'Content-Profile': schema }
        : {}),
    },
    ...(method === 'POST' ? { body: JSON.stringify(parameters) } : {}),
    redirect: 'error',
    signal: globalThis.AbortSignal.timeout(10000),
  });
}

it('leaves /me read-only and ignores metadata without an Auth-owned Discord identity', async () => {
  expect((await api('/api/v1/me', newcomerToken)).status).toBe(403);
  const response = await api(bootstrapPath, newcomerToken, 'POST');
  expect(response.status).toBe(403);
  expect(await response.json()).toMatchObject({
    error: { code: 'DISCORD_IDENTITY_REQUIRED' },
  });
  expect((await api('/api/v1/me', newcomerToken)).status).toBe(403);
});

it('initializes exactly one player across concurrent HTTP and direct RPC calls', async () => {
  // The password session predates the synthetic linked identity. Bootstrap
  // uses the current Auth identity, with no claim of a real Discord login.
  addDiscordIdentity(newcomer);

  const responses = await Promise.all([
    ...Array.from({ length: 4 }, () =>
      api(bootstrapPath, newcomerToken, 'POST'),
    ),
    ...Array.from({ length: 4 }, () => directBootstrap(newcomerToken)),
  ]);
  const contexts = [];
  for (const [index, response] of responses.entries()) {
    expect(response.status).toBe(200);
    const payload = await response.json();
    if (index < 4) {
      expect(response.headers.get('Cache-Control')).toBe('no-store');
      contexts.push(payload);
    } else {
      expect(payload.status).toBe('ok');
      contexts.push(payload.context);
    }
  }
  const first = contexts[0];
  expect(first).toEqual({
    playerId: expect.any(String),
    capabilities: [],
    characters: [],
    canAccessCampus: false,
  });
  for (const context of contexts) expect(context).toEqual(first);
  expect(
    await (await api(bootstrapPath, newcomerToken, 'POST')).json(),
  ).toEqual(first);
  expect(await (await api('/api/v1/me', newcomerToken)).json()).toEqual(first);
});

it('returns the same existing player context and rejects an attempt to claim that Discord account', async () => {
  addDiscordIdentity(actor);
  const current = await (await api('/api/v1/me', actorToken)).json();
  expect(await (await api(bootstrapPath, actorToken, 'POST')).json()).toEqual(
    current,
  );

  sql(
    `delete from auth.identities where user_id = '${actor.authId}' and provider = 'discord';`,
  );
  addDiscordIdentity(teacher, actor.discordId);
  const conflict = await api(bootstrapPath, teacherToken, 'POST');
  expect(conflict.status).toBe(409);
  expect(await conflict.json()).toEqual({
    error: {
      code: 'IDENTITY_LINK_CONFLICT',
      message: 'The player link requires operator review.',
      requestId: conflict.headers.get('X-Request-Id'),
    },
  });
  expect(await (await api('/api/v1/me', actorToken)).json()).toEqual(current);
});

it('blocks invalid tokens and denies RPC target selection or private schema access', async () => {
  const [header, payload, signature] = newcomerToken.split('.');
  const invalid = `${header}.${payload}.${signature[0] === 'A' ? 'B' : 'A'}${signature.slice(1)}`;
  expect((await api(bootstrapPath, invalid, 'POST')).status).toBe(401);
  expect((await directBootstrap(invalid)).ok).toBe(false);
  expect((await directBootstrap()).ok).toBe(false);
  expect(
    (await directBootstrap(newcomerToken, { player_id: actor.playerId })).ok,
  ).toBe(false);
  expect((await directBootstrap(newcomerToken, {}, 'GET')).ok).toBe(false);
  expect(
    (await directBootstrap(newcomerToken, {}, 'POST', 'account_bootstrap')).ok,
  ).toBe(false);
});

it('rejects a revoked session through both HTTP and PostgREST', async () => {
  sql(`delete from auth.sessions where user_id = '${newcomer.authId}';`);
  expect((await api(bootstrapPath, newcomerToken, 'POST')).status).toBe(401);
  const direct = await directBootstrap(newcomerToken);
  expect(await direct.json()).toEqual({ status: 'unauthenticated' });
});

const charactersPath = '/api/v1/characters';
const directCharacterRpc = (rpc, token, parameters, schema = 'public') =>
  globalThis.fetch(`${url}/rest/v1/rpc/${rpc}`, {
    method: 'POST',
    headers: {
      apikey: publishableKey,
      ...(token ? { Authorization: `Bearer ${token}` } : {}),
      'Content-Type': 'application/json',
      'Content-Profile': schema,
    },
    body: JSON.stringify(parameters),
    redirect: 'error',
    signal: globalThis.AbortSignal.timeout(10000),
  });

const directCharacters = (...args) =>
  directCharacterRpc('player_characters', ...args);

it('writes and submits an owned sheet through real Auth and PostgREST', async () => {
  const created = await api(charactersPath, actorToken, 'POST', {
    kind: 'staff_member',
    firstName: 'Fictional',
    backstory: 'Synthetic private narrative',
  });
  expect(created.status).toBe(201);
  expect(created.headers.get('Cache-Control')).toBe('no-store');
  const draft = await created.json();
  expect(draft).toMatchObject({
    firstName: 'Fictional',
    houseId: null,
    validationStatus: 'draft',
  });
  const details = `${charactersPath}/${draft.id}`;
  const submit = `${details}/submit`;
  const listed = await (await api(charactersPath, actorToken)).json();
  expect(listed).toContainEqual(
    expect.objectContaining({ id: draft.id, firstName: 'Fictional' }),
  );
  expect(JSON.stringify(listed)).not.toContain('Synthetic private narrative');
  expect(await (await api(details, actorToken)).json()).toEqual(draft);
  expect((await api(details, teacherToken)).status).toBe(404);
  expect(
    (
      await api(details, teacherToken, 'PATCH', {
        expectedRevision: draft.revision,
        firstName: 'Intruder',
      })
    ).status,
  ).toBe(404);
  expect(
    (
      await api(submit, actorToken, 'POST', {
        expectedRevision: draft.revision,
      })
    ).status,
  ).toBe(422);

  const edits = await Promise.all(
    ['One', 'Two'].map((lastName) =>
      api(details, actorToken, 'PATCH', {
        expectedRevision: draft.revision,
        lastName,
        personality: 'Inventive\r'.repeat(5),
        physicalDescription: 'A fictional description\r\n'.repeat(5),
        backstory: 'A fictional past\n'.repeat(10),
        age: 24,
        birthDate: '2002-01-01',
        occupation: 'Archivist',
        faceClaim: 'A fictional illustration',
      }),
    ),
  );
  expect(edits.map(({ status }) => status).sort()).toEqual([200, 409]);
  const conflict = await edits.find(({ status }) => status === 409).json();
  expect(conflict.error.code).toBe('CHARACTER_REVISION_CONFLICT');
  const edited = await edits.find(({ status }) => status === 200).json();
  expect(edited.revision).not.toBe(draft.revision);
  expect(await (await api(details, actorToken)).json()).toEqual(edited);
  const submitted = await api(submit, actorToken, 'POST', {
    expectedRevision: edited.revision,
  });
  expect(submitted.status).toBe(200);
  const submittedSheet = await submitted.json();
  expect(submittedSheet).toMatchObject({
    validationStatus: 'submitted',
    useStatus: 'active',
  });
  expect(
    (
      await api(submit, actorToken, 'POST', {
        expectedRevision: submittedSheet.revision,
      })
    ).status,
  ).toBe(409);
  const player = await (await api('/api/v1/me', actorToken)).json();
  expect(player.capabilities).not.toContain('boosts.manage');
  expect(player.characters).toContainEqual({
    id: draft.id,
    validationStatus: 'submitted',
    useStatus: 'active',
    canAccessCampus: false,
  });
});

it('uses the real inbox RPC for pagination, unread counts and owned read receipts', async () => {
  const inbox = '/api/v1/notifications';
  const first = await api(`${inbox}?limit=1`, actorToken);
  expect(first.status).toBe(200);
  expect(first.headers.get('Cache-Control')).toBe('no-store');
  const {
    items: [notification],
  } = await first.json();
  expect(notification).toMatchObject({
    kind: 'character_submitted',
    houseId: null,
    readAt: null,
  });

  const readPath = `${inbox}/${notification.id}/read`;
  expect((await api(readPath, teacherToken, 'PATCH')).status).toBe(404);
  expect(
    (await api(`${inbox}?before=${notification.id}`, teacherToken)).status,
  ).toBe(400);
  const foreign = await directCharacterRpc(
    'player_notifications',
    teacherToken,
    {
      operation: 'mark_read',
      notification_id: notification.id,
    },
  );
  expect(await foreign.json()).toEqual({ status: 'notification_not_found' });

  const count = async () =>
    (await (await api(`${inbox}/unread-count`, actorToken)).json()).unreadCount;
  const before = await count();
  expect(before).toBeGreaterThan(0);
  const responses = await Promise.all([
    api(readPath, actorToken, 'PATCH'),
    api(readPath, actorToken, 'PATCH'),
  ]);
  expect(responses.map(({ status }) => status)).toEqual([200, 200]);
  const receipts = await Promise.all(
    responses.map((response) => response.json()),
  );
  expect(receipts[0]).toEqual({
    id: notification.id,
    readAt: expect.any(String),
  });
  expect(receipts[1]).toEqual(receipts[0]);
  expect(await count()).toBe(before - 1);
  expect((await api(inbox)).status).toBe(401);
});

it('keeps catalogs and direct character access scoped to eligible sessions', async () => {
  const clubs = await api('/api/v1/catalogs/clubs', actorToken);
  expect(clubs.status).toBe(200);
  const entries = await clubs.json();
  expect(entries).toContainEqual(
    expect.objectContaining({ slug: 'bde', memberCapacity: 10 }),
  );
  expect(entries.map(({ slug }) => slug)).not.toContain('droit');
  expect((await api('/api/v1/catalogs/houses')).status).toBe(401);
  const unlinkedSession = await signIn(unlinked);
  expect((await api('/api/v1/catalogs/programs', unlinkedSession)).status).toBe(
    403,
  );
  expect((await directCharacters(undefined, { operation: 'list' })).ok).toBe(
    false,
  );
  expect(
    (
      await directCharacters(
        actorToken,
        { operation: 'list' },
        'character_lifecycle',
      )
    ).ok,
  ).toBe(false);
  expect(
    await (
      await directCharacters(teacherToken, {
        operation: 'detail',
        target_id: actorCharacter,
      })
    ).json(),
  ).toEqual({ status: 'not_found' });
  expect(
    await (
      await directCharacters(actorToken, {
        operation: 'create',
        fields: { kind: 'student', houseId: null, playerId: teacher.playerId },
      })
    ).json(),
  ).toEqual({ status: 'invalid_request' });
  sql(`delete from auth.sessions where user_id = '${unlinked.authId}';`);
  expect(
    await (
      await directCharacters(unlinkedSession, { operation: 'list' })
    ).json(),
  ).toEqual({ status: 'unauthenticated' });
  expect((await api(charactersPath, unlinkedSession)).status).toBe(401);
});

it('grants exactly one of six concurrent requests the last remaining slot', async () => {
  const capacityPath = `${charactersPath}/capacity`;
  const capacity = await (await api(capacityPath, actorToken)).json();
  expect(capacity.available).toBeGreaterThan(0);
  for (let index = 1; index < capacity.available; index++) {
    expect(
      (await api(charactersPath, actorToken, 'POST', { kind: 'citizen' }))
        .status,
    ).toBe(201);
  }
  const requests = Array.from({ length: 6 }, (_, index) =>
    index % 2 === 0
      ? api(charactersPath, actorToken, 'POST', { kind: 'citizen' })
      : directCharacters(actorToken, {
          operation: 'create',
          fields: { kind: 'citizen' },
        }),
  );
  const outcomes = await Promise.all(
    requests.map(async (request, index) => {
      const response = await request;
      const payload = await response.json();
      if (index % 2 === 0) {
        expect([201, 409]).toContain(response.status);
        return response.status === 201 ? 'ok' : payload.error.code;
      }
      expect(response.status).toBe(200);
      return payload.status === 'capacity_reached'
        ? 'CHARACTER_CAPACITY_REACHED'
        : payload.status;
    }),
  );
  expect(outcomes.filter((outcome) => outcome === 'ok')).toHaveLength(1);
  expect(
    outcomes.filter((outcome) => outcome === 'CHARACTER_CAPACITY_REACHED'),
  ).toHaveLength(5);
  expect(await (await api(capacityPath, actorToken)).json()).toEqual({
    total: capacity.total,
    used: capacity.total,
    available: 0,
  });
}, 15000);

const staffQueuePath = '/api/v1/staff/characters';
const staffReviewPath = (id) => `${staffQueuePath}/${id}/reviews`;
const ownerReviewPath = (id) => `${charactersPath}/${id}/reviews`;
const directStaff = (...args) =>
  directCharacterRpc('staff_character_reviews', ...args);
const directReviewHistory = (...args) =>
  directCharacterRpc('player_character_review_history', ...args);

it('checks live reviewer authority and isolates direct review history', async () => {
  const ownerFixture = randomUUID();
  sql(`
    update private.characters set validation_status = 'submitted' where id = '${actorCharacter}';
    insert into private.characters (id, player_id, kind, validation_status, use_status)
      values ('${ownerFixture}', '${teacher.playerId}', 'student', 'submitted', 'suspended');
    insert into private.staff_capabilities (staff_actor_id, capability)
      values ('${actor.playerId}', 'characters.review') on conflict do nothing;
  `);
  try {
    expect((await api(staffQueuePath)).status).toBe(401);
    expect((await api(staffQueuePath, teacherToken)).status).toBe(403);
    expect((await directStaff(undefined, { operation: 'queue' })).ok).toBe(
      false,
    );
    expect(
      (
        await directStaff(
          actorToken,
          { operation: 'queue' },
          'character_review',
        )
      ).ok,
    ).toBe(false);
    expect(
      await (await directStaff(teacherToken, { operation: 'queue' })).json(),
    ).toEqual({ status: 'forbidden' });
    const queue = await api(staffQueuePath, actorToken);
    expect(queue.status).toBe(200);
    expect(queue.headers.get('Cache-Control')).toBe('no-store');
    const { items } = await queue.json();
    expect(items.map(({ id }) => id)).toContain(ownerFixture);
    expect(items.map(({ id }) => id)).not.toContain(actorCharacter);

    const own = await api(`${charactersPath}/${actorCharacter}`, actorToken);
    const ownRevision = (await own.json()).revision;
    expect(
      (
        await api(staffReviewPath(actorCharacter), actorToken, 'POST', {
          expectedRevision: ownRevision,
          decision: 'approved',
        })
      ).status,
    ).toBe(404);

    const detail = await api(`${staffQueuePath}/${ownerFixture}`, actorToken);
    expect(detail.status).toBe(200);
    const draft = await detail.json();
    const houses = await (
      await api('/api/v1/catalogs/houses', actorToken)
    ).json();
    const [house] = houses;
    const approve = {
      decision: 'approved',
      expectedRevision: draft.revision,
      houseId: house.id,
      comment: 'Fictional player-facing comment',
    };
    const result = await api(
      staffReviewPath(ownerFixture),
      actorToken,
      'POST',
      approve,
    );
    expect(result.status).toBe(201);
    const recorded = await result.json();
    expect(recorded).toEqual({
      characterId: ownerFixture,
      revision: expect.any(String),
      houseId: house.id,
      refusalCount: 0,
      archivedAt: null,
      review: {
        decision: 'approved',
        reviewedAt: expect.any(String),
        comment: approve.comment,
        assignedHouseId: house.id,
        examinedRevision: draft.revision,
        archivedCharacter: false,
        externalEvidence: null,
      },
    });
    expect(recorded.revision).not.toBe(draft.revision);
    const inbox = await (
      await api('/api/v1/notifications', teacherToken)
    ).json();
    expect(
      inbox.items.filter((entry) => entry.characterId === ownerFixture),
    ).toEqual([
      expect.objectContaining({
        kind: 'character_approved',
        houseId: house.id,
      }),
    ]);
    expect(JSON.stringify(inbox)).not.toContain(approve.comment);

    const ownHistory = await api(ownerReviewPath(ownerFixture), teacherToken);
    expect(ownHistory.status).toBe(200);
    expect(await ownHistory.json()).toEqual([recorded.review]);
    expect(
      await (
        await directReviewHistory(teacherToken, { target_id: ownerFixture })
      ).json(),
    ).toEqual({ status: 'ok', data: [recorded.review] });
    expect((await api(ownerReviewPath(ownerFixture), actorToken)).status).toBe(
      404,
    );
    expect(
      await (
        await directReviewHistory(actorToken, { target_id: ownerFixture })
      ).json(),
    ).toEqual({ status: 'not_found' });
    expect(
      await (await api(staffReviewPath(ownerFixture), actorToken)).json(),
    ).toEqual([recorded.review]);
    expect(
      (await api(`${staffQueuePath}/${ownerFixture}`, actorToken)).status,
    ).toBe(404);

    const me = await (await api('/api/v1/me', teacherToken)).json();
    expect(me.characters).toContainEqual({
      id: ownerFixture,
      validationStatus: 'approved',
      useStatus: 'suspended',
      canAccessCampus: false,
    });

    sql(
      `delete from private.staff_capabilities where staff_actor_id = '${actor.playerId}';`,
    );
    expect((await api(staffQueuePath, actorToken)).status).toBe(403);
    expect(
      await (
        await directStaff(actorToken, {
          operation: 'history',
          target_id: ownerFixture,
        })
      ).json(),
    ).toEqual({ status: 'forbidden' });
  } finally {
    sql(
      `delete from private.staff_capabilities where staff_actor_id = '${actor.playerId}';`,
    );
  }
});

it('archives the third refusal and serializes a staff reopening against the last slot', async () => {
  const externalUrl =
    'https://docs.google.com/document/d/synthetic-character/view';
  const create = await api(charactersPath, teacherToken, 'POST', {
    kind: 'citizen',
    sheetMode: 'external',
    externalUrl,
    firstName: 'Fictional',
    lastName: 'Archive',
    age: 22,
    birthDate: '2004-02-01',
    faceClaim: 'Fictional art',
  });
  expect(create.status).toBe(201);
  let sheet = await create.json();
  const details = `${charactersPath}/${sheet.id}`;
  const submit = async () => {
    const response = await api(`${details}/submit`, teacherToken, 'POST', {
      expectedRevision: sheet.revision,
    });
    expect(response.status).toBe(200);
    sheet = await response.json();
  };
  const capacityPath = `${charactersPath}/capacity`;
  const roomBeforeReview = await (await api(capacityPath, teacherToken)).json();
  sql(`insert into private.staff_capabilities (staff_actor_id, capability)
    values ('${actor.playerId}', 'characters.review') on conflict do nothing;`);

  await submit();
  for (const decision of ['approved', 'rejected']) {
    expect(
      (
        await api(staffReviewPath(sheet.id), actorToken, 'POST', {
          expectedRevision: sheet.revision,
          decision,
          comment: 'Fixture feedback',
        })
      ).status,
    ).toBe(422);
  }
  const examinedRevision = sheet.revision;
  const inaccessible = await directStaff(actorToken, {
    operation: 'decide',
    target_id: sheet.id,
    decision_input: {
      expectedRevision: examinedRevision,
      decision: 'changes_requested',
      comment: 'Document inaccessible',
    },
  });
  expect(await inaccessible.json()).toMatchObject({
    status: 'ok',
    data: {
      refusalCount: 0,
      review: {
        examinedRevision,
        comment: 'Document inaccessible',
        externalEvidence: { url: externalUrl, attested: false },
      },
    },
  });
  expect(
    await (await api(ownerReviewPath(sheet.id), teacherToken)).json(),
  ).toMatchObject([
    {
      examinedRevision,
      externalEvidence: { url: externalUrl, attested: false },
    },
  ]);
  sheet = await (await api(details, teacherToken)).json();
  const decide = async (decision) => {
    const payload = {
      expectedRevision: sheet.revision,
      decision,
      comment: 'Fixture feedback',
      externalAttested: true,
    };
    const response = await api(
      staffReviewPath(sheet.id),
      actorToken,
      'POST',
      payload,
    );
    const outcome = await response.json();
    expect(response.status).toBe(201);
    expect(outcome.review).toMatchObject({
      examinedRevision: sheet.revision,
      externalEvidence: { url: externalUrl, attested: true },
    });
    expect(
      (await api(staffReviewPath(sheet.id), actorToken, 'POST', payload))
        .status,
    ).toBeGreaterThanOrEqual(404);
    sheet = await (await api(details, teacherToken)).json();
    return outcome;
  };
  for (const count of [1, 2, 3]) {
    await submit();
    const result = await decide('rejected');
    expect(result.refusalCount).toBe(count);
    expect(Boolean(result.archivedAt)).toBe(count === 3);
    expect(sheet.actions.canEdit).toBe(count < 3);
    if (count < 3) {
      const updated = await api(details, teacherToken, 'PATCH', {
        expectedRevision: sheet.revision,
        nickname: `Edited after refusal ${count}`,
      });
      expect(updated.status).toBe(200);
      sheet = await updated.json();
    }
  }
  expect((await (await api(capacityPath, teacherToken)).json()).used).toBe(
    roomBeforeReview.used - 1,
  );
  expect(
    await (await api(charactersPath, teacherToken)).json(),
  ).not.toContainEqual(expect.objectContaining({ id: sheet.id }));
  expect(
    await (await api(`${charactersPath}/archives`, teacherToken)).json(),
  ).toContainEqual(expect.objectContaining({ id: sheet.id }));
  expect(
    (await (await api('/api/v1/me', teacherToken)).json()).characters,
  ).not.toContainEqual(expect.objectContaining({ id: sheet.id }));
  expect((await api(details, actorToken)).status).toBe(404);
  expect(
    (
      await api(details, teacherToken, 'PATCH', {
        expectedRevision: sheet.revision,
        firstName: 'Locked',
      })
    ).status,
  ).toBe(409);
  const staffArchives = `${staffQueuePath}/archives`;
  expect((await api(staffArchives, actorToken)).status).toBe(403);

  for (
    let used = roomBeforeReview.used - 1;
    used < roomBeforeReview.total;
    used++
  ) {
    expect(
      (await api(charactersPath, teacherToken, 'POST', { kind: 'citizen' }))
        .status,
    ).toBe(201);
  }
  const requestId = randomUUID();
  const requestBody = {
    requestId,
    expectedRevision: sheet.revision,
    reason: 'Fictional reason',
  };
  const ownerRequests = `${details}/reopening-requests`;
  const staffRequests = `${staffQueuePath}/${sheet.id}/reopening-requests`;
  expect(
    (await api(ownerRequests, teacherToken, 'POST', requestBody)).status,
  ).toBe(201);
  expect(
    (await (await api(details, teacherToken)).json()).actions
      .canRequestReopening,
  ).toBe(false);
  expect(
    (
      await api(ownerRequests, teacherToken, 'POST', {
        ...requestBody,
        requestId: randomUUID(),
      })
    ).status,
  ).toBe(409);
  expect((await api(ownerRequests, actorToken)).status).toBe(404);

  sql(`insert into private.staff_capabilities (staff_actor_id, capability)
    values ('${actor.playerId}', 'characters.reopen');`);
  const archive = await api(staffArchives, actorToken);
  expect(archive.status).toBe(200);
  expect((await archive.json()).items).toContainEqual(
    expect.objectContaining({ id: sheet.id, pendingRequestId: requestId }),
  );
  const staffDetail = await api(
    `${staffQueuePath}/${sheet.id}/archive`,
    actorToken,
  );
  expect(staffDetail.status).toBe(200);
  expect((await staffDetail.json()).reviews).toHaveLength(4);

  const resolution = {
    requestId,
    expectedRevision: sheet.revision,
    decision: 'accepted',
    justification: 'Fictional justification',
  };
  expect(
    (await api(staffRequests, actorToken, 'POST', resolution)).status,
  ).toBe(409);
  sql(`insert into private.staff_actors (player_id) values ('${teacher.playerId}');
    insert into private.staff_capabilities (staff_actor_id, capability)
      values ('${teacher.playerId}', 'characters.reopen');`);
  try {
    expect(
      (await api(staffRequests, teacherToken, 'POST', resolution)).status,
    ).toBe(404);
  } finally {
    sql(`delete from private.staff_capabilities where staff_actor_id = '${teacher.playerId}';
      delete from private.staff_actors where player_id = '${teacher.playerId}';`);
  }
  const confirmation = (confirmed) => `insert into private.boost_confirmations
    (player_id, confirmed_active_boosts, confirmed_by, reason)
    values ('${teacher.playerId}', ${confirmed}, '${actor.playerId}', 'Synthetic capacity test')`;
  const capacityLock = `do $$begin perform private.lock_character_capacity('${teacher.playerId}'); end$$`;
  const reopenHttp = () => api(staffRequests, actorToken, 'POST', resolution);

  sql(confirmation(1));
  const reduced = await whileBlocked(capacityLock, reopenHttp, confirmation(0));
  expect(reduced.status).toBe(409);
  expect((await reduced.json()).error.code).toBe('CHARACTER_CAPACITY_REACHED');

  sql(confirmation(1));
  const revoked = await whileBlocked(
    capacityLock,
    reopenHttp,
    `delete from private.staff_capabilities where staff_actor_id = '${actor.playerId}' and capability = 'characters.reopen'`,
  );
  expect(revoked.status).toBe(403);
  sql(`insert into private.staff_capabilities (staff_actor_id, capability)
    values ('${actor.playerId}', 'characters.reopen');`);
  const [reopen, createDraft] = await Promise.all([
    directCharacterRpc('character_reopening', actorToken, {
      operation: 'resolve',
      target_id: sheet.id,
      args: resolution,
    }),
    api(charactersPath, teacherToken, 'POST', { kind: 'citizen' }),
  ]);
  const result = await reopen.json();
  expect(
    [result.status === 'ok', createDraft.status === 201].filter(Boolean),
  ).toHaveLength(1);
  if (result.status !== 'ok') {
    expect(result.status).toBe('capacity_reached');
    sql(confirmation(2));
    expect(
      (await api(staffRequests, actorToken, 'POST', resolution)).status,
    ).toBe(200);
  }
  expect(
    (await api(staffRequests, actorToken, 'POST', resolution)).status,
  ).toBe(404);
  sheet = await (await api(details, teacherToken)).json();
  expect(sheet).toMatchObject({
    archivedAt: null,
    refusalCount: 3,
    validationStatus: 'draft',
  });
  expect(await (await api(ownerRequests, teacherToken)).json()).toMatchObject([
    { decision: 'accepted' },
  ]);
  await submit();
  const refused = await decide('rejected');
  expect(refused).toMatchObject({
    refusalCount: 4,
    archivedAt: expect.any(String),
  });
  expect(
    await (await api(ownerReviewPath(sheet.id), teacherToken)).json(),
  ).toHaveLength(5);
  expect(
    (await api(ownerRequests, teacherToken, 'POST', requestBody)).status,
  ).toBe(409);
  const nextRequest = {
    ...requestBody,
    requestId: randomUUID(),
    expectedRevision: sheet.revision,
  };
  expect(
    (await api(ownerRequests, teacherToken, 'POST', nextRequest)).status,
  ).toBe(201);
  const staffInbox = await api('/api/v2/notifications?limit=50', actorToken);
  expect(staffInbox.status).toBe(200);
  const staffAlerts = (await staffInbox.json()).items.filter(
    (item) => item.characterId === sheet.id && item.audience === 'staff_reopen',
  );
  expect(staffAlerts).toEqual([
    expect.objectContaining({ kind: 'character_reopening_requested' }),
  ]);
  const [reopeningAlert] = staffAlerts;
  const decline = {
    requestId: nextRequest.requestId,
    expectedRevision: sheet.revision,
    decision: 'declined',
    justification: 'Fictional decline',
  };
  const results = await Promise.all([
    api(staffRequests, actorToken, 'POST', decline),
    api(staffRequests, actorToken, 'POST', decline),
  ]);
  expect(results.map(({ status }) => status).sort()).toEqual([200, 409]);
  expect(
    (await (await api(details, teacherToken)).json()).actions
      .canRequestReopening,
  ).toBe(true);
  expect(
    (await api(ownerRequests, teacherToken, 'POST', nextRequest)).status,
  ).toBe(409);
  expect(
    (await (await api(ownerRequests, teacherToken)).json()).map(
      ({ decision }) => decision,
    ),
  ).toEqual(['accepted', 'declined']);
  sql(`delete from private.staff_capabilities where staff_actor_id = '${actor.playerId}'
    and capability = 'characters.reopen';`);
  expect(
    (
      await api(
        `/api/v2/notifications/${reopeningAlert.id}/read`,
        actorToken,
        'PATCH',
      )
    ).status,
  ).toBe(404);
  expect((await api(staffArchives, actorToken)).status).toBe(403);
  const events = await (
    await api('/api/v1/notifications?limit=50', teacherToken)
  ).json();
  expect(
    events.items
      .filter((item) => item.characterId === sheet.id)
      .map((item) => item.kind)
      .sort(),
  ).toEqual(
    [
      'character_archived',
      'character_archived',
      'character_changes_requested',
      'character_rejected',
      'character_rejected',
      'character_rejected',
      'character_rejected',
      'character_reopening_accepted',
      'character_reopening_declined',
      'character_reopening_requested',
      'character_reopening_requested',
      'character_submitted',
      'character_submitted',
      'character_submitted',
      'character_submitted',
      'character_submitted',
    ].sort(),
  );
  expect(JSON.stringify(events)).not.toMatch(
    /Document inaccessible|Fixture feedback|Fictional justification|docs\.google\.com/,
  );
}, 30000);

it('rejects a new House assignment when deactivation commits during the shared-lock wait', async () => {
  const target = randomUUID();
  const version = randomUUID();
  const [house] = await (
    await api('/api/v1/catalogs/houses', actorToken)
  ).json();
  sql(`insert into private.characters (id, player_id, kind, validation_status, revision)
    values ('${target}', '${teacher.playerId}', 'student', 'submitted', '${version}');
    insert into private.staff_capabilities (staff_actor_id, capability)
    values ('${actor.playerId}', 'characters.review') on conflict do nothing;`);
  try {
    const outcome = await whileBlocked(
      `update public.houses set is_active = false where id = '${house.id}'`,
      () =>
        api(staffReviewPath(target), actorToken, 'POST', {
          decision: 'approved',
          houseId: house.id,
          expectedRevision: version,
        }),
      'select 1',
    );
    expect(outcome.status).toBe(422);
    expect((await outcome.json()).error.code).toBe('INVALID_CHARACTER_HOUSE');
    expect(
      await (await api(ownerReviewPath(target), teacherToken)).json(),
    ).toEqual([]);
  } finally {
    sql(`update public.houses set is_active = true where id = '${house.id}';`);
  }
}, 12000);

it('commits only one concurrent staff decision across HTTP and direct PostgREST', async () => {
  const target = randomUUID();
  const version = randomUUID();
  sql(`
    insert into private.characters (id, player_id, kind, validation_status, revision)
      values ('${target}', '${teacher.playerId}', 'teacher', 'submitted', '${version}');
    insert into private.staff_capabilities (staff_actor_id, capability)
      values ('${actor.playerId}', 'characters.review') on conflict do nothing;
  `);
  try {
    const decisions = await Promise.all([
      api(staffReviewPath(target), actorToken, 'POST', {
        expectedRevision: version,
        decision: 'approved',
      }),
      directStaff(actorToken, {
        operation: 'decide',
        target_id: target,
        decision_input: {
          expectedRevision: version,
          decision: 'rejected',
          comment: 'Fictional example',
        },
      }),
    ]);
    const [http, direct] = decisions;
    const directResult = await direct.json();
    expect(direct.status).toBe(200);
    if (http.status === 201) {
      expect(directResult).toEqual({ status: 'not_submitted' });
    } else {
      expect(http.status).toBe(409);
      expect((await http.json()).error.code).toBe('CHARACTER_NOT_SUBMITTED');
      expect(directResult.status).toBe('ok');
    }
    const history = await (
      await api(ownerReviewPath(target), teacherToken)
    ).json();
    expect(history).toHaveLength(1);
    expect(history[0].decision).toBe(
      http.status === 201 ? 'approved' : 'rejected',
    );
    const me = await (await api('/api/v1/me', teacherToken)).json();
    expect(me.characters).toContainEqual({
      id: target,
      validationStatus: history[0].decision,
      useStatus: 'active',
      canAccessCampus: history[0].decision === 'approved',
    });
    const retired = await signIn(actor);
    sql(`delete from auth.sessions where user_id = '${actor.authId}';`);
    expect((await api(staffQueuePath, retired)).status).toBe(401);
    expect(
      await (await directStaff(retired, { operation: 'queue' })).json(),
    ).toEqual({ status: 'unauthenticated' });
  } finally {
    sql(
      `delete from private.staff_capabilities where staff_actor_id = '${actor.playerId}';`,
    );
  }
}, 15000);

it('serializes boost confirmations, preserves sheets and scopes the staff API', async () => {
  actorToken = await signIn(actor);
  const path = `/api/v1/staff/boosts/${teacher.playerId}`;
  expect((await api(path, teacherToken)).status).toBe(403);
  const forbidden = await api(path, actorToken);
  expect(forbidden.status).toBe(403);
  expect((await forbidden.json()).error.code).toBe(
    'BOOST_MANAGEMENT_FORBIDDEN',
  );
  sql(`insert into private.staff_capabilities(staff_actor_id,capability)
    values ('${actor.playerId}','boosts.manage');`);
  try {
    const found = await api(
      '/api/v1/staff/boosts?q=' + teacher.discordId,
      actorToken,
    );
    expect(await found.json()).toEqual([
      { playerId: teacher.playerId, discordId: teacher.discordId },
    ]);
    const baseline = await (await api(path, actorToken)).json();
    expect(baseline.total).toBe(5 + baseline.confirmed);
    expect(baseline.observation).toBeNull();
    sql(`insert into private.boost_observations (player_id,status,observed_at)
      values ('${teacher.playerId}','boosting',now()-interval '1 hour');`);
    const stale = await (await api(path, actorToken)).json();
    expect(stale.observation).toMatchObject({
      status: 'boosting',
      stale: true,
    });
    expect(stale.total).toBe(baseline.total);
    const concurrent = await Promise.all(
      [baseline.confirmed + 1, baseline.confirmed + 2].map((confirmed) =>
        api(path, actorToken, 'POST', {
          revision: baseline.revision,
          confirmed,
          reason: 'Concurrent fixture confirmation',
        }),
      ),
    );
    expect(concurrent.map((response) => response.status).sort()).toEqual([
      200, 409,
    ]);
    const won = await concurrent
      .find((response) => response.status === 200)
      .json();
    expect(BigInt(won.revision)).toBeGreaterThan(BigInt(baseline.revision));
    expect(won.history[0]).toMatchObject({
      previous: baseline.confirmed,
      confirmed: won.confirmed,
      actorId: actor.playerId,
    });

    while (
      (await (await api('/api/v1/characters/capacity', teacherToken)).json())
        .used <= 5
    )
      expect(
        (await api(charactersPath, teacherToken, 'POST', { kind: 'citizen' }))
          .status,
      ).toBe(201);
    const count = sql(
      `select count(*) from private.characters where player_id='${teacher.playerId}'`,
    );
    const loss = await api(path, actorToken, 'POST', {
      revision: won.revision,
      confirmed: 0,
      reason: 'Fixture boosts ended',
    });
    expect(loss.status).toBe(200);
    const reduced = await loss.json();
    expect(reduced).toMatchObject({
      confirmed: 0,
      total: 5,
      available: 0,
      over: expect.any(Number),
    });
    expect(reduced.over).toBeGreaterThan(0);
    expect(reduced.history[0].previous).toBe(won.confirmed);
    expect(
      sql(
        `select count(*) from private.characters where player_id='${teacher.playerId}'`,
      ),
    ).toBe(count);
    expect(
      (await api(charactersPath, teacherToken, 'POST', { kind: 'citizen' }))
        .status,
    ).toBe(409);

    const regained = await api(path, actorToken, 'POST', {
      revision: reduced.revision,
      confirmed: 4,
      reason: 'Fixture new confirmation',
    });
    expect(regained.status).toBe(200);
    expect((await regained.json()).total).toBe(9);
    expect(
      sql(
        `select count(*) from private.characters where player_id='${teacher.playerId}'`,
      ),
    ).toBe(count);

    const rejectedCreate = await whileBlocked(
      `do $$ begin perform private.lock_character_capacity('${teacher.playerId}'); end $$`,
      () => api(charactersPath, teacherToken, 'POST', { kind: 'citizen' }),
      `insert into private.boost_confirmations(player_id, confirmed_active_boosts, confirmed_by, reason)
        values ('${teacher.playerId}', 0, '${actor.playerId}', 'Fixture reduction while creation waits')`,
    );
    expect(rejectedCreate.status).toBe(409);

    sql("update recette.configuration set mode='read_only';");
    expect((await api(path, actorToken)).status).toBe(200);
    expect(
      (
        await api(path, actorToken, 'POST', {
          revision: reduced.revision,
          confirmed: 0,
          reason: 'Read only',
        })
      ).status,
    ).toBe(503);
  } finally {
    sql(`update recette.configuration set mode='staff';
      delete from private.staff_capabilities where staff_actor_id='${actor.playerId}' and capability='boosts.manage';`);
  }
  expect((await api(path, actorToken)).status).toBe(403);
}, 16000);
