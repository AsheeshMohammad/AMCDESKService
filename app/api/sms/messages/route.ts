import { createClient } from '@supabase/supabase-js'
import { recordAndSendSms } from '@/lib/sms-delivery'
import { toWhatsAppE164 } from '@/lib/whatsapp'

type SendRequest = { tenantId?: unknown; customerId?: unknown; message?: unknown }
const managerRoles = new Set(['owner', 'admin', 'manager'])
const uuidPattern = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i

function jsonError(message: string, status: number) {
  return Response.json({ error: message }, { status })
}

export async function POST(request: Request) {
  const accessToken = request.headers.get('authorization')?.replace(/^Bearer\s+/i, '').trim()
  if (!accessToken) return jsonError('Sign in before sending an SMS.', 401)

  let body: SendRequest
  try {
    body = await request.json() as SendRequest
  } catch {
    return jsonError('Request body must be valid JSON.', 400)
  }
  if (typeof body.tenantId !== 'string' || !uuidPattern.test(body.tenantId)
    || typeof body.customerId !== 'string' || !uuidPattern.test(body.customerId)
    || typeof body.message !== 'string') {
    return jsonError('Select a customer and enter a message.', 400)
  }
  const message = body.message.trim()
  if (!message || message.length > 1600) return jsonError('SMS text must be between 1 and 1,600 characters.', 400)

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
  if (!membership || !managerRoles.has(membership.role)) return jsonError('You do not have permission to send workspace SMS.', 403)

  const { data: customer, error: customerError } = await supabase
    .from('customers')
    .select('id, phone, sms_opt_in')
    .eq('tenant_id', body.tenantId)
    .eq('id', body.customerId)
    .maybeSingle()
  if (customerError) return jsonError(`Could not load customer: ${customerError.message}`, 500)
  if (!customer) return jsonError('Customer was not found in this workspace.', 404)
  if (!customer.sms_opt_in) return jsonError('This customer has not opted in to SMS messages.', 403)

  const phone = toWhatsAppE164(customer.phone)
  if (!phone) return jsonError('This customer does not have a valid mobile number.', 400)

  try {
    const result = await recordAndSendSms(supabase, {
      tenantId: body.tenantId,
      customerId: customer.id,
      phone,
      body: message,
      createdBy: userResult.user.id,
    })
    return Response.json({ sent: true, warning: result.warning ?? undefined })
  } catch (error) {
    return jsonError(error instanceof Error ? error.message : 'Could not send SMS.', 502)
  }
}
