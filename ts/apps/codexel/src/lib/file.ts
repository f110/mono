const imageTypes: Record<string, string> = {
  png: 'image/png',
  jpg: 'image/jpeg',
  jpeg: 'image/jpeg',
  gif: 'image/gif',
  webp: 'image/webp',
  ico: 'image/x-icon',
  svg: 'image/svg+xml',
}

const extension = (path: string) => path.split('.').pop()?.toLowerCase() ?? ''

export const isMarkdown = (path: string) => ['md', 'markdown'].includes(extension(path))

export const isSvg = (path: string) => extension(path) === 'svg'

// imageType returns the media type of the image. It is undefined if the file is not an image.
export const imageType = (path: string): string | undefined => imageTypes[extension(path)]

// resolveReference returns the path in the repository referred by the URL in the file. The URL starting with / is
// relative to the root of the repository like GitHub. It returns undefined if the URL is out of the repository.
export const resolveReference = (file: string, url: string): string | undefined => {
  const base = new URL(file.split('/').map(encodeURIComponent).join('/'), 'http://repository.invalid')
  try {
    const u = new URL(url, base)
    return u.origin === base.origin ? decodeURIComponent(u.pathname.slice(1)) : undefined
  } catch {
    return undefined
  }
}
