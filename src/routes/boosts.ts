import { createRoute, z, type OpenAPIHono } from '@hono/zod-openapi';
import { staffReviewBrowserCors } from '../config/cors';
import {
  body,
  commonErrors,
  failureResponse,
  invalid,
  multipleFailures,
  read,
  requestCharacterData,
  success,
  write,
} from '../lib/character-http';
import { noStore } from '../middleware/authentication';
import type { AppEnv } from '../middleware/request-context';

const path = '/api/v1/staff/boosts';
const detailPath = '/api/v1/staff/boosts/{playerId}';
const revision = z.string().regex(/^[0-9]{1,19}$/);
const count = z.number().int().nonnegative();
const timestamp = z.iso.datetime({ offset: true });
const player = z.strictObject({
  playerId: z.uuid(),
  discordId: z.string().regex(/^[0-9]{1,20}$/),
});
const details = player.extend({
  revision,
  confirmed: count,
  total: count,
  used: count,
  available: count,
  over: count,
  observation: z
    .strictObject({
      status: z.enum(['boosting', 'not_boosting', 'absent']),
      observedAt: timestamp,
      stale: z.boolean(),
    })
    .nullable(),
  history: z.array(
    z.strictObject({
      revision,
      previous: count,
      confirmed: count,
      actorId: z.uuid(),
      at: timestamp,
      reason: z.string(),
    }),
  ),
});
const list = z.array(player);
const errors = {
  ...commonErrors,
  403: multipleFailures('boost_forbidden', 'recette_forbidden'),
};
const detailErrors = {
  ...errors,
  404: failureResponse('boost_player_not_found'),
};
const params = z.strictObject({ playerId: z.uuid() });
const searchRoute = createRoute({
  ...read,
  method: 'get',
  path,
  operationId: 'searchBoostPlayers',
  summary: 'Find admitted players by Discord ID prefix or exact player UUID',
  request: {
    query: z.strictObject({
      q: z.union([z.string().regex(/^[0-9]{3,20}$/), z.uuid()]),
      after: z.uuid().optional(),
    }),
  },
  responses: {
    ...errors,
    200: success(list, 'Up to 25 matching players, sorted by UUID.'),
  },
});
const detailRoute = createRoute({
  ...read,
  method: 'get',
  path: detailPath,
  operationId: 'getBoostDetails',
  summary: 'Read boost history, observation and character usage',
  request: { params, query: z.strictObject({ before: revision.optional() }) },
  responses: {
    ...detailErrors,
    200: success(details, 'Current boost record and up to 25 history entries.'),
  },
});
const confirmRoute = createRoute({
  ...write,
  method: 'post',
  path: detailPath,
  operationId: 'confirmBoostCount',
  summary: 'Append a staff-confirmed boost count',
  request: {
    params,
    body: body(
      z.strictObject({
        revision,
        confirmed: count.max(2147483647),
        reason: z.string().trim().min(1).max(500),
      }),
    ),
  },
  responses: {
    ...detailErrors,
    409: failureResponse('revision_conflict'),
    413: failureResponse('too_large'),
    200: success(details, 'Current boost record after confirmation.'),
  },
});

export function registerBoostRoutes(app: OpenAPIHono<AppEnv>) {
  app.use(path, noStore, staffReviewBrowserCors);
  app.use(path + '/:playerId', noStore, staffReviewBrowserCors);
  app.openapi(
    searchRoute,
    async (c) => {
      const { q, after } = c.req.valid('query');
      return c.json(
        await requestCharacterData(c, list, (client) =>
          client.rpc('staff_boosts', {
            operation: 'search',
            search: q,
            after_player: after,
          }),
        ),
        200,
      );
    },
    invalid,
  );
  app.openapi(
    detailRoute,
    async (c) => {
      const { playerId } = c.req.valid('param');
      return c.json(
        await requestCharacterData(c, details, (client) =>
          client.rpc('staff_boosts', {
            operation: 'detail',
            target: playerId,
            before_revision: c.req.valid('query').before,
          }),
        ),
        200,
      );
    },
    invalid,
  );
  app.openapi(
    confirmRoute,
    async (c) => {
      const { playerId } = c.req.valid('param');
      const { revision, confirmed, reason } = c.req.valid('json');
      return c.json(
        await requestCharacterData(c, details, (client) =>
          client.rpc('staff_boosts', {
            operation: 'confirm',
            target: playerId,
            expected_revision: revision,
            boost_count: confirmed,
            motivation: reason,
          }),
        ),
        200,
      );
    },
    invalid,
  );
}
