const indiaMobilePattern = /^\+91[6-9]\d{9}$/

export async function sendMsg91FlowSms(phone: string, message: string, flowId?: string | null) {
  const authKey = process.env.MSG91_AUTH_KEY
  const selectedFlowId = flowId || process.env.MSG91_SMS_FLOW_ID
  if (!authKey || !selectedFlowId) {
    throw new Error('MSG91 is not configured. Set MSG91_AUTH_KEY and MSG91_SMS_FLOW_ID on the server.')
  }
  if (!indiaMobilePattern.test(phone)) {
    throw new Error('SMS delivery currently supports valid Indian mobile numbers only.')
  }
  if (!message.trim() || message.length > 1600) {
    throw new Error('SMS text must be between 1 and 1,600 characters.')
  }

  const response = await fetch('https://control.msg91.com/api/v5/flow', {
    method: 'POST',
    headers: {
      authkey: authKey,
      'Content-Type': 'application/json',
    },
    body: JSON.stringify({
      template_id: selectedFlowId,
      short_url: '0',
      recipients: [{ mobiles: phone.slice(1), VAR1: message.trim() }],
    }),
    signal: AbortSignal.timeout(10000),
    cache: 'no-store',
  })

  let result: unknown
  try {
    result = await response.json()
  } catch {
    throw new Error(`MSG91 returned an unreadable response (HTTP ${response.status}).`)
  }
  const providerResult = typeof result === 'object' && result !== null
    ? result as { type?: unknown; message?: unknown; request_id?: unknown }
    : null
  if (!response.ok || providerResult?.type === 'error') {
    const detail = typeof providerResult?.message === 'string'
      ? providerResult.message
      : `MSG91 returned HTTP ${response.status}.`
    throw new Error(detail)
  }

  return typeof providerResult?.request_id === 'string' ? providerResult.request_id : null
}
