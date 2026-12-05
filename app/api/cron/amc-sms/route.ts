import { createClient } from '@supabase/supabase-js'
import { recordAndSendSms } from '@/lib/sms-delivery'
import { relationRecord, renderSmsTemplate } from '@/lib/sms-templates'
import { toWhatsAppE164 } from '@/lib/whatsapp'

export const runtime = 'nodejs'

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === 'object' && value !== null
}

export async function GET(request: Request) {
  const cronSecret = process.env.CRON_SECRET
  if (!cronSecret || request.headers.get('authorization') !== `Bearer ${cronSecret}`) {
    return Response.json({ error: 'Unauthorized.' }, { status: 401 })
  }

  const supabaseUrl = process.env.NEXT_PUBLIC_SUPABASE_URL
  const serviceRoleKey = process.env.SUPABASE_SERVICE_ROLE_KEY
  if (!supabaseUrl || !serviceRoleKey) {
    return Response.json({ error: 'Supabase service credentials are not configured on the server.' }, { status: 503 })
  }
  const supabase = createClient(supabaseUrl, serviceRoleKey, {
    auth: { autoRefreshToken: false, persistSession: false },
  })

  const { data: rules, error: rulesError } = await supabase
    .from('notification_rules')
    .select('id, tenant_id, name, message_template, settings')
    .eq('channel', 'sms')
    .eq('trigger_type', 'amc_expiry')
    .eq('is_enabled', true)
  if (rulesError) return Response.json({ error: `Could not load expiry rules: ${rulesError.message}` }, { status: 500 })

  const today = new Date().toISOString().slice(0, 10)
  const warnings: string[] = []
  let sent = 0
  let skipped = 0

  for (const rule of rules ?? []) {
    if (typeof rule.message_template !== 'string' || !rule.message_template.trim()) {
      warnings.push(`${rule.name}: message template is empty.`)
      continue
    }
    const settings = isRecord(rule.settings) ? rule.settings : {}
    const configuredDays = Number(settings.days_before ?? 7)
    const daysBefore = Number.isInteger(configuredDays) && configuredDays >= 1 && configuredDays <= 90 ? configuredDays : 7
    const targetDate = new Date(`${today}T00:00:00.000Z`)
    targetDate.setUTCDate(targetDate.getUTCDate() + daysBefore)
    const targetDateString = targetDate.toISOString().slice(0, 10)

    const { data: contracts, error: contractsError } = await supabase
      .from('amc_contracts')
      .select('id, contract_number, ends_on, amount, customer:customers!amc_contracts_customer_tenant_fk(id, full_name, phone, sms_opt_in)')
      .eq('tenant_id', rule.tenant_id)
      .in('status', ['Active', 'Expiring soon'])
      .eq('ends_on', targetDateString)
      .limit(1000)
    if (contractsError) {
      warnings.push(`${rule.name}: could not load due contracts: ${contractsError.message}`)
      continue
    }

    for (const contract of contracts ?? []) {
      const customer = relationRecord(contract.customer)
      if (!customer || customer.sms_opt_in !== true) {
        skipped += 1
        continue
      }
      const phone = typeof customer.phone === 'string' ? toWhatsAppE164(customer.phone) : null
      if (!phone) {
        warnings.push(`${rule.name}: customer ${String(customer.id)} has no valid mobile number.`)
        continue
      }
      const message = renderSmsTemplate(rule.message_template, {
        customer_name: String(customer.full_name ?? ''),
        contract_number: String(contract.contract_number ?? ''),
        expiry_date: String(contract.ends_on ?? ''),
        amount: String(contract.amount ?? ''),
        job_number: '',
        service_type: '',
        status: '',
        invoice_number: '',
      })
      const flowId = typeof settings.msg91_flow_id === 'string' ? settings.msg91_flow_id : null
      try {
        const delivery = await recordAndSendSms(supabase, {
          tenantId: rule.tenant_id,
          customerId: String(customer.id),
          phone,
          body: message,
          createdBy: null,
          notificationRuleId: rule.id,
          automationKey: `${rule.id}:amc_expiry:${contract.id}:${targetDateString}`,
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
  }

  return Response.json({ sent, skipped, warnings })
}
