export function renderSmsTemplate(template: string, values: Record<string, string>) {
  return template.replace(/\{\{?\s*([a-z_]+)\s*\}\}?/gi, (token, key: string) => values[key.toLowerCase()] ?? token)
}

export function relationRecord(value: unknown): Record<string, unknown> | null {
  if (Array.isArray(value)) return value.length > 0 ? relationRecord(value[0]) : null
  return typeof value === 'object' && value !== null ? value as Record<string, unknown> : null
}
