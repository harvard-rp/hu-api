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
const enrichedPage = page.extend({
  items: z
    .array(
      notification.extend({
        audience: z.enum(['player', 'staff_review', 'staff_reopen']),
      }),
    )
    .max(50),
});
const unread = z.strictObject({ unreadCount: z.int().nonnegative() });
const receipt = z.strictObject({ id: z.uuid(), readAt: timestamp });
const errors = {
  ...commonErrors,
  400: failureResponse('invalid_notification_request'),
};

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
  for (const version of ['v1', 'v2'] as const) {
    const base = `/api/${version}/notifications` as const;
    const suffix = version === 'v2' ? '_v2' : '';
    const listSchema = version === 'v2' ? enrichedPage : page;
    const listRoute = createRoute({
      ...read,
      method: 'get',
      path: base,
      operationId: `listNotifications${suffix}`,
      summary:
        version === 'v2'
          ? 'List personal notifications and current staff alerts'
          : 'List personal notifications',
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
      responses: {
        ...errors,
        200: success(listSchema, 'Page of notifications.'),
      },
    });
    const countRoute = createRoute({
      ...read,
      method: 'get',
      path: `${base}/unread-count` as const,
      operationId: `countUnreadNotifications${suffix}`,
      summary: 'Count the current player’s unread notifications',
      responses: {
        ...errors,
        200: success(unread, 'Unread notification count.'),
      },
    });
    const markRoute = createRoute({
      ...read,
      method: 'patch',
      path: `${base}/{notificationId}/read` as const,
      operationId: `markNotificationRead${suffix}`,
      summary: 'Mark an owned notification as read',
      description:
        'Repeating this operation returns the original read timestamp.',
      request: { query, params: z.strictObject({ notificationId: z.uuid() }) },
      responses: {
        ...errors,
        200: success(receipt, 'Notification read receipt.'),
        404: failureResponse('notification_not_found'),
      },
    });

    for (const route of [listRoute, countRoute]) {
      app.use(route.path, noStore, authenticatedBrowserCors);
    }
    app.use(
      `${base}/:notificationId/read`,
      noStore,
      notificationWriteBrowserCors,
    );
    app.openapi(
      listRoute,
      async (c) => {
        const { before, limit } = c.req.valid('query');
        return c.json(
          await request(c, listSchema, {
            operation: `list${suffix}`,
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
        c.json(
          await request(c, unread, { operation: `unread_count${suffix}` }),
          200,
        ),
      validate,
    );
    app.openapi(
      markRoute,
      async (c) =>
        c.json(
          await request(c, receipt, {
            operation: `mark_read${suffix}`,
            notification_id: c.req.valid('param').notificationId,
          }),
          200,
        ),
      validate,
    );
  }
}
