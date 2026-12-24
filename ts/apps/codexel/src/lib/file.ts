const imageTypes: Record<string, string> = {
  png: 'image/png',
  jpg: 'image/jpeg',
  jpeg: 'image/jpeg',
  gif: 'image/gif',
  webp: 'image/webp',
  ico: 'image/x-icon',
}

const extension = (path: string) => path.split('.').pop()?.toLowerCase() ?? ''

export const isMarkdown = (path: string) => ['md', 'markdown'].includes(extension(path))

// imageType returns the media type of the image. It is undefined if the file is not an image.
export const imageType = (path: string): string | undefined => imageTypes[extension(path)]
