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
