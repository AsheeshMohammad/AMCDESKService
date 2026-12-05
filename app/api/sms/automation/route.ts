import { createClient } from '@supabase/supabase-js'
import { recordAndSendSms } from '@/lib/sms-delivery'
import { relationRecord, renderSmsTemplate } from '@/lib/sms-templates'
import { toWhatsAppE164 } from '@/lib/whatsapp'

const managerRoles = new Set(['owner', 'admin', 'manager'])
const supportedEvents = new Set(['job_created', 'job_status', 'invoice_created'])
const uuidPattern = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i

function jsonError(message: string, status: number) {
  return Response.json({ error: message }, { status })
}

export async function POST(request: Request) {
  const accessToken = request.headers.get('authorization')?.replace(/^Bearer\s+/i, '').trim()
  if (!accessToken) return jsonError('Sign in before running SMS automation.', 401)

  let body: { tenantId?: unknown; eventType?: unknown; recordId?: unknown }
  try {
    body = await request.json()
  } catch {
    return jsonError('Request body must be valid JSON.', 400)
  }
  if (typeof body.tenantId !== 'string' || !uuidPattern.test(body.tenantId)
    || typeof body.recordId !== 'string' || !uuidPattern.test(body.recordId)
    || typeof body.eventType !== 'string' || !supportedEvents.has(body.eventType)) {
    return jsonError('Unsupported SMS automation event.', 400)
  }
  const eventType = body.eventType as 'job_created' | 'job_status' | 'invoice_created'

  const supabaseUrl = process.env.NEXT_PUBLIC_SUPABASE_URL
  const supabaseAnonKey = process.env.NEXT_PUBLIC_SUPABASE_ANON_KEY
  if (!supabaseUrl || !supabaseAnonKey) return jsonError('Supabase is not configured on the server.', 503)
  const supabase = createClient(supabaseUrl, supabaseAnonKey, {
    auth: { autoRefreshToken: false, persistSession: false },
    global: { headers: { Authorization: `Bearer ${accessToken}` } },
  })

  const { data: userResult, error: userError } = await supabase.auth.getUser(accessToken)
  if (userError || !userResult.user) return jsonError('Your session is invalid or expired. Sign in again.', 401)
  const { data: membership, error: membershipError } = await supabase
    .from('tenant_memberships')
    .select('role')
    .eq('tenant_id', body.tenantId)
    .eq('user_id', userResult.user.id)
    .maybeSingle()
  if (membershipError) return jsonError(`Could not verify workspace access: ${membershipError.message}`, 500)
  if (!membership || !managerRoles.has(membership.role)) return jsonError('You do not have permission to run SMS automation.', 403)

  const { data: rules, error: rulesError } = await supabase
    .from('notification_rules')
    .select('id, name, message_template, settings')
    .eq('tenant_id', body.tenantId)
    .eq('channel', 'sms')
    .eq('trigger_type', eventType)
    .eq('is_enabled', true)
  if (rulesError) return jsonError(`Could not load SMS automation rules: ${rulesError.message}`, 500)
  if (!rules?.length) return Response.json({ sent: 0, skipped: 0, warnings: [] })

  let record: Record<string, unknown> | null
  let recordError: Error | null
  if (eventType === 'invoice_created') {
    const result = await supabase
      .from('invoices')
      .select('id, invoice_number, total, updated_at, customer:customers!invoices_customer_tenant_fk(id, full_name, phone, sms_opt_in)')
      .eq('tenant_id', body.tenantId)
      .eq('id', body.recordId)
      .maybeSingle()
    record = result.data as unknown as Record<string, unknown> | null
    recordError = result.error
  } else {
    const result = await supabase
      .from('service_jobs')
      .select('id, job_number, status, service_type, scheduled_at, updated_at, customer:customers!service_jobs_customer_tenant_fk(id, full_name, phone, sms_opt_in)')
      .eq('tenant_id', body.tenantId)
      .eq('id', body.recordId)
      .maybeSingle()
    record = result.data as unknown as Record<string, unknown> | null
    recordError = result.error
  }
  if (recordError) return jsonError(`Could not load the event record: ${recordError.message}`, 500)
  if (!record) return jsonError('The event record does not exist in this workspace.', 404)

  const customer = relationRecord(record.customer)
  if (!customer || customer.sms_opt_in !== true) return Response.json({ sent: 0, skipped: rules.length, warnings: [] })
  const phone = typeof customer.phone === 'string' ? toWhatsAppE164(customer.phone) : null
  if (!phone) return jsonError('The opted-in customer does not have a valid mobile number.', 400)

  const eventValues: Record<string, string> = {
    customer_name: String(customer.full_name ?? ''),
    job_number: String(record.job_number ?? ''),
    service_type: String(record.service_type ?? ''),
    status: String(record.status ?? ''),
    invoice_number: String(record.invoice_number ?? ''),
    amount: String(record.total ?? ''),
    expiry_date: '',
    scheduled_date: typeof record.scheduled_at === 'string' ? new Date(record.scheduled_at).toLocaleDateString('en-IN') : '',
  }
  const eventVersion = eventType === 'job_status'
    ? `${String(record.updated_at ?? '')}:${String(record.status ?? '')}`
    : String(record.id)
  const warnings: string[] = []
  let sent = 0
  let skipped = 0

  for (const rule of rules) {
    if (typeof rule.message_template !== 'string' || !rule.message_template.trim()) {
      warnings.push(`${rule.name}: message template is empty.`)
      continue
    }
    const settings = typeof rule.settings === 'object' && rule.settings !== null
      ? rule.settings as Record<string, unknown>
      : {}
    const flowId = typeof settings.msg91_flow_id === 'string' ? settings.msg91_flow_id : null
    const message = renderSmsTemplate(rule.message_template, eventValues)
    try {
      const delivery = await recordAndSendSms(supabase, {
        tenantId: body.tenantId,
        customerId: String(customer.id),
        phone,
        body: message,
        createdBy: userResult.user.id,
        notificationRuleId: rule.id,
        automationKey: `${rule.id}:${eventType}:${record.id}:${eventVersion}`,
        flowId,
      })
      if (delivery.duplicate) skipped += 1
      else {
        sent += 1
        if (delivery.warning) warnings.push(`${rule.name}: ${delivery.warning}`)
      }
    } catch (error) {
      warnings.push(`${rule.name}: ${error instanceof Error ? error.message : 'SMS delivery failed.'}`)
    }
  }

  return Response.json({ sent, skipped, warnings })
}
