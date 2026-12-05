# AMC Desk

AMC Desk is a multi-tenant service-operations app built with Next.js, Supabase Auth, and Postgres. Customer and operational records are loaded from Supabase; the application does not include browser-side demo records or a local-data fallback.

## Run locally

1. Create a Supabase project.
2. In the Supabase SQL Editor, run [`supabase/schema.sql`](./supabase/schema.sql). Rerun this file after schema updates; it adds business contact fields and replaces the workspace RLS policies. The old `supabase/fix-workspace-rls.sql` helper is retired because it disabled row-level security; it now fails with instructions to use the schema instead.
3. Copy `.env.example` to `.env.local` and set your Supabase project URL and publishable key:

   ```dotenv
   NEXT_PUBLIC_SUPABASE_URL=https://YOUR_PROJECT.supabase.co
   NEXT_PUBLIC_SUPABASE_ANON_KEY=YOUR_SUPABASE_PUBLISHABLE_OR_ANON_KEY
   ```

4. In Supabase Authentication, set the **Site URL** to `https://amcdesks.online` and configure the allowed sign-in methods and redirect URLs for `https://amcdesks.online/**` and `https://*.amcdesks.online/**` (plus local development URLs and any deployed preview host you use). Signup and confirmation-email resends redirect verification to `https://amcdesks.online`.
5. Install and start the app:

   ```bash
   npm install
   npm run dev
   ```

If a verification email does not arrive, check **Supabase Dashboard → Authentication → Logs** and your SMTP provider logs for send errors, confirm email signup is enabled, verify the sender/domain settings, and check spam/rate limits. Supabase's built-in mailer is intended for testing and may restrict recipients; configure custom SMTP for production delivery. Ensure the confirmation template uses `{{ .ConfirmationURL }}`. The redirect setting controls where a verified user lands; SMTP/provider settings control whether the email is delivered.

To inspect recent audit entries in the Supabase SQL Editor, run:

```sql
select occurred_at, transaction_id, actor_id, tenant_id, table_name, operation, record_id, changed_fields
from audit.row_change_log
order by occurred_at desc
limit 100;
```

From the sign-in screen choose **Register Company**, enter the company and admin details, then finish registration. The database creates a company slug and owner membership atomically. The slug is based on the company name (for example, `ROControl` becomes `rocontrol`); if that subdomain is taken, a number is appended. The registration-complete screen shows the workspace link, such as `https://rocontrol.amcdesks.online`. To make company links accessible, point both `amcdesks.online` and a wildcard `*.amcdesks.online` DNS record to this app deployment, and configure the hosting provider with the root domain and wildcard domain using TLS. Supabase sessions are shared between the platform and company subdomains using Secure, SameSite cookies.

## Backend-managed menus

The sidebar and mobile navigation load enabled menu entries from `public.workspace_menu_items`, filtered by the signed-in member's role using row-level security. The schema seeds defaults for existing workspaces and for newly registered companies. Workspace owners and admins can update `label`, `sort_order`, `is_enabled`, and `visible_roles` for their workspace in the Supabase SQL Editor.

## SMS and notification automation

SMS delivery uses MSG91 Flow API from server routes. Configure an approved MSG91 Flow/DLT template that accepts the message text as `VAR1`, then set these server-only environment variables:

```dotenv
MSG91_AUTH_KEY=your_msg91_auth_key
MSG91_SMS_FLOW_ID=your_approved_flow_id
SUPABASE_SERVICE_ROLE_KEY=your_supabase_service_role_key
CRON_SECRET=your_random_cron_secret
```

Never expose or commit these values. `MSG91_SMS_FLOW_ID` is the fallback flow for manual messages; an SMS automation rule can override it with its own flow ID. The server currently sends to Indian mobile numbers only.

In Customers, record SMS consent only after a customer explicitly agrees. The SMS Messages page sends one-to-one SMS to opted-in customers. Notification Automation rules support SMS for service job booking, job status change, invoice creation, and AMC expiry reminders. Templates can use `{customer_name}`, `{job_number}`, `{service_type}`, `{status}`, `{invoice_number}`, `{amount}`, `{expiry_date}`, and `{scheduled_date}`. AMC reminder rules use `days_before` (default 7, maximum 90); the Vercel cron runs daily at 03:00 UTC and requires `CRON_SECRET` plus `SUPABASE_SERVICE_ROLE_KEY`. Set the MSG91 flow ID on each rule if it differs from the manual-send flow. MSG91 must have the corresponding approved DLT template and variable mapping configured before sending.

After updating an existing Supabase project, rerun [`supabase/schema.sql`](./supabase/schema.sql) to add menu rows, SMS consent/message tables, row-level security, and audit triggers. Deploy the app with the server environment variables above to enable sending and scheduled AMC reminders.

## Backend included

- Tenant and membership tables; membership-based row-level security on operational data. Every customer, technician, and operational data query is filtered by `tenant_id` and independently protected by database RLS.
- Authenticated database function for atomic company/subdomain creation and owner membership assignment; clients cannot directly add themselves to arbitrary tenants.
- Composite foreign keys that prevent records from referencing another tenant's customer, purifier, technician, or job.
- Customer, purifier, technician, service job, AMC, inventory, invoice, catalog, WhatsApp message, notification-rule, inventory transaction, and service-reading tables.
- Tenant-scoped table operations for customer creation, job booking, status updates, and dashboard totals.
- Tenant-first indexes and paginated customer/job tables in the UI.
- The selected workspace, page, and color theme persist across refreshes in the current browser tab. Dashboard and report summaries use a short-lived session cache with background refresh; customer and service records are not cached in browser storage.
- Committed inserts, updates, and deletes on application tables are recorded in the private `audit.row_change_log` schema/table for 90 days. Logs capture actor, tenant, table, record ID, transaction ID, operation, and changed column names, but not customer field values. Query them from the Supabase SQL Editor; failed/rolled-back writes and Auth email delivery are not captured by these database triggers and must be checked in PostgreSQL/Supabase provider logs.

The UI supports creating customers, service jobs, AMC contracts, technicians, stock items, catalog items, invoices, and notification rules, plus service-job status updates. Reports can graph customer growth, job volume/status, AMC contract end dates, and paid revenue as interactive 2D bar, line, pie, and donut charts, plus 3D columns and trends.

## Meta WhatsApp Cloud API

The WhatsApp inbox sends one-to-one text messages through Meta's Cloud API. Sending is restricted to opted-in customers who messaged the configured business number within the previous 24 hours; bulk sends and template messages are not enabled.

1. In the [Meta for Developers](https://developers.facebook.com/) dashboard, create or select a Business app, add the WhatsApp product, and open **WhatsApp > API Setup**:
   - Copy the **Temporary access token** to `META_WHATSAPP_ACCESS_TOKEN` for initial testing. For production, create a System User token in Meta Business Settings with the required WhatsApp permissions and use that instead.
   - Copy the registered sender's **Phone number ID** (not the displayed phone number) to `META_WHATSAPP_PHONE_NUMBER_ID`.
   - In **App settings > Basic**, copy the **App secret** to `META_WHATSAPP_APP_SECRET`.
   - Set `META_WHATSAPP_VERIFY_TOKEN` to a random secret string you generate; enter the same string when configuring the webhook in Meta.
   - Set `META_GRAPH_API_VERSION` to a currently supported Graph API version shown in Meta's documentation.
   - `META_WHATSAPP_TENANT_ID` is the AMC Desk workspace UUID, not a Meta ID. Find it with `select id, name from public.tenants;`.
2. In your Supabase project's **Project Settings > API**, copy the **service_role** key to `SUPABASE_SERVICE_ROLE_KEY`. It is only for the server-side webhook; never expose or commit it.
3. Configure the Meta webhook callback URL as `https://YOUR_APP_HOST/api/whatsapp/webhook`, enter the same value as `META_WHATSAPP_VERIFY_TOKEN`, and subscribe to the `messages` field. Meta's webhook signature is checked against `META_WHATSAPP_APP_SECRET`.
4. Rerun [`supabase/schema.sql`](./supabase/schema.sql) to add WhatsApp consent and normalized phone-number fields. New customers are not opted in by default. Record consent only after the customer explicitly agrees. Use full international numbers for non-Indian customers; 10-digit Indian numbers are normalized with country code `+91`.

Inbound webhook messages are matched by normalized phone number and stored in the workspace inbox. Unmatched or ambiguous numbers are ignored. The 24-hour reply window is checked on the server immediately before sending. Meta credentials are never sent to the browser.

## Deployment and scale

The schema and UI are tenant-scoped and use indexed, bounded queries to support growth beyond 1,000 customers and thousands of authenticated users. Capacity for 10,000 users depends on the selected Supabase compute, connection, and Auth limits; load-test with expected concurrency and upgrade/tune the project as needed. Do not expose a Supabase service-role key in the browser. The app uses only the publishable/anon key, with RLS as the data boundary.

The SQL file creates no seed data and does not delete existing database rows. If the earlier demo schema was already applied, review any old demo tenant and records in Supabase before deciding whether to remove them.
For an existing tenant, add membership rows for its real users directly through the `tenant_memberships` table. The app and RLS policies enforce tenant membership and role access.
