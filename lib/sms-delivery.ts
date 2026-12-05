import type { SupabaseClient } from '@supabase/supabase-js'
import { sendMsg91FlowSms } from '@/lib/msg91'

type SmsDelivery = {
  tenantId: string
  customerId: string
  phone: string
  body: string
  createdBy: string | null
  notificationRuleId?: string | null
  automationKey?: string | null
  flowId?: string | null
}

export async function recordAndSendSms(supabase: SupabaseClient, sms: SmsDelivery) {
  const { data: queued, error: queueError } = await supabase
    .from('sms_messages')
    .insert({
      tenant_id: sms.tenantId,
      customer_id: sms.customerId,
      notification_rule_id: sms.notificationRuleId ?? null,
      body: sms.body,
      delivery_status: 'queued',
      automation_key: sms.automationKey ?? null,
      created_by: sms.createdBy,
    })
    .select('id')
    .single()

  if (queueError || !queued) {
    if (queueError?.code === '23505' && sms.automationKey) return { duplicate: true, warning: null }
    throw new Error(`Could not record the outgoing SMS: ${queueError?.message ?? 'No message record was returned.'}`)
  }

  try {
    const providerMessageId = await sendMsg91FlowSms(sms.phone, sms.body, sms.flowId)
    const { error: saveError } = await supabase
      .from('sms_messages')
      .update({
        delivery_status: 'sent',
        provider_message_id: providerMessageId,
        sent_at: new Date().toISOString(),
      })
      .eq('tenant_id', sms.tenantId)
      .eq('id', queued.id)

    return {
      duplicate: false,
      warning: saveError ? `MSG91 accepted the SMS, but its final status could not be saved: ${saveError.message}` : null,
    }
  } catch (error) {
    const detail = error instanceof Error ? error.message : 'SMS delivery failed.'
    const { error: statusError } = await supabase
      .from('sms_messages')
      .update({ delivery_status: 'failed' })
      .eq('tenant_id', sms.tenantId)
      .eq('id', queued.id)
    throw new Error(`${detail}${statusError ? ` Message status update failed: ${statusError.message}` : ''}`)
  }
}
