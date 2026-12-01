export const platformDomain = 'amcdesks.online'

export function tenantWorkspaceUrl(slug: string) {
  return `https://${slug}.${platformDomain}`
}
