import { useEffect, useState } from 'react'
import { useQuery } from '@connectrpc/connect-query'
import { Box, Typography } from '@mui/material'
import { RepositoryService } from '../connect/codexel_pb.js'
import { imageType } from '../lib/file.ts'

// FileImage shows the image file at the revision.
export const FileImage = ({
  repoPath,
  revision,
  file,
  alt,
  title,
}: {
  repoPath: string
  revision: string
  file: string
  alt?: string
  title?: string
}) => {
  const { data, error } = useQuery(RepositoryService.method.getFile, { path: repoPath, revision, file }, { staleTime: Infinity })
  const [url, setUrl] = useState<string>()

  useEffect(() => {
    if (!data) {
      return
    }
    const u = URL.createObjectURL(new Blob([data.content as BlobPart], { type: imageType(file) }))
    setUrl(u)
    return () => {
      URL.revokeObjectURL(u)
      setUrl(undefined)
    }
  }, [data, file])

  if (error) {
    return (
      <Typography component="span" variant="body2" color="error">
        {error.message}
      </Typography>
    )
  }
  return url && <Box component="img" src={url} alt={alt} title={title} sx={{ maxWidth: '100%' }} />
}
