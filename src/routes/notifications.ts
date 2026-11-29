import { createRoute, z, type OpenAPIHono } from '@hono/zod-openapi';
import type { Context } from 'hono';

import {
  authenticatedBrowserCors,
  notificationWriteBrowserCors,
} from '../config/cors';
import {
  CharacterRequestError,
  commonErrors,
  failureResponse,
  query,
  read,
  requestCharacterData,
  success,
} from '../lib/character-http';
import type { Database } from '../lib/supabase/database.types';
import { noStore } from '../middleware/authentication';
import type { AppEnv } from '../middleware/request-context';

const timestamp = z.iso.datetime({ offset: true });
const notification = z.strictObject({
  id: z.uuid(),
  kind: z.enum([
    'character_submitted',
    'character_changes_requested',
    'character_approved',
    'character_rejected',
    'character_archived',
    'character_reopening_requested',
    'character_reopening_accepted',
    'character_reopening_declined',
  ]),
  characterId: z.uuid(),
  houseId: z.uuid().nullable(),
  createdAt: timestamp,
  readAt: timestamp.nullable(),
});
const page = z.strictObject({
  items: z.array(notification).max(50),
  nextCursor: z.uuid().nullable(),
});
const unread = z.strictObject({ unreadCount: z.int().nonnegative() });
const receipt = z.strictObject({ id: z.uuid(), readAt: timestamp });
const errors = {
  ...commonErrors,
  400: failureResponse('invalid_notification_request'),
};

const listRoute = createRoute({
  ...read,
  method: 'get',
  path: '/api/v1/notifications',
  operationId: 'listNotifications',
  summary: 'List owned notifications, newest first',
  description: 'Use nextCursor from the previous page as before.',
  request: {
    query: z.strictObject({
      limit: z
        .string()
        .regex(/^(?:[1-9]|[1-4][0-9]|50)$/)
        .optional()
        .openapi({
          description: 'Page size from 1 to 50. Defaults to 20.',
        }),
      before: z.uuid().optional(),
    }),
  },
  responses: { ...errors, 200: success(page, 'Page of notifications.') },
});
const countRoute = createRoute({
  ...read,
  method: 'get',
  path: '/api/v1/notifications/unread-count',
  operationId: 'countUnreadNotifications',
  summary: 'Count the current player’s unread notifications',
  responses: { ...errors, 200: success(unread, 'Unread notification count.') },
});
const markRoute = createRoute({
  ...read,
  method: 'patch',
  path: '/api/v1/notifications/{notificationId}/read',
  operationId: 'markNotificationRead',
  summary: 'Mark an owned notification as read',
  description: 'Repeating this operation returns the original read timestamp.',
  request: { query, params: z.strictObject({ notificationId: z.uuid() }) },
  responses: {
    ...errors,
    200: success(receipt, 'Notification read receipt.'),
    404: failureResponse('notification_not_found'),
  },
});

function request<S extends z.ZodType>(
  c: Context<AppEnv>,
  schema: S,
  input: Database['public']['Functions']['player_notifications']['Args'],
) {
  return requestCharacterData(c, schema, (client) =>
    client.rpc('player_notifications', input),
  );
}

function validate(result: { success: boolean }): undefined {
  if (!result.success)
    throw new CharacterRequestError('invalid_notification_request');
}

export function registerNotificationRoutes(app: OpenAPIHono<AppEnv>) {
  for (const route of [listRoute, countRoute]) {
    app.use(route.path, noStore, authenticatedBrowserCors);
  }
  app.use(
    '/api/v1/notifications/:notificationId/read',
    noStore,
    notificationWriteBrowserCors,
  );
  app.openapi(
    listRoute,
    async (c) => {
      const { before, limit } = c.req.valid('query');
      return c.json(
        await request(c, page, {
          operation: 'list',
          page_size: limit === undefined ? undefined : Number(limit),
          before_id: before,
        }),
        200,
      );
    },
    validate,
  );
  app.openapi(
    countRoute,
    async (c) =>
      c.json(await request(c, unread, { operation: 'unread_count' }), 200),
    validate,
  );
  app.openapi(
    markRoute,
    async (c) =>
      c.json(
        await request(c, receipt, {
          operation: 'mark_read',
          notification_id: c.req.valid('param').notificationId,
        }),
        200,
      ),
    validate,
  );
}
