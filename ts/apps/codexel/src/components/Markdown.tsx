import { createContext, isValidElement, useContext, useId } from 'react'
import { Alert, Box } from '@mui/material'
import { useQuery } from '@tanstack/react-query'
import ReactMarkdown, { type Components } from 'react-markdown'
import remarkGfm from 'remark-gfm'
import { resolveReference } from '../lib/file.ts'
import { FileImage } from './FileImage.tsx'

// MarkdownSource is the file at the revision which has the text of Markdown.
type MarkdownSource = { repoPath: string; revision: string; file: string }

const SourceContext = createContext<MarkdownSource | undefined>(undefined)

// Mermaid renders the diagram. mermaid is loaded only when the diagram is shown because it is large. securityLevel
// strict sanitizes the diagram because it is written by the agents and the files in the repository.
const Mermaid = ({ code }: { code: string }) => {
  const id = useId().replace(/[^a-zA-Z0-9]/g, '')
  const { data, error } = useQuery({
    queryKey: ['mermaid', code],
    queryFn: async () => {
      const { default: mermaid } = await import('mermaid')
      mermaid.initialize({ startOnLoad: false, securityLevel: 'strict' })
      const { svg } = await mermaid.render(`mermaid${id}`, code)
      return svg
    },
    staleTime: Infinity,
    retry: false,
  })

  if (error) {
    return (
      <>
        <Alert severity="warning">{error.message}</Alert>
        <pre>{code}</pre>
      </>
    )
  }
  return <Box sx={{ '& svg': { maxWidth: '100%', height: 'auto' } }} dangerouslySetInnerHTML={{ __html: data ?? '' }} />
}

// MarkdownImage shows the image. The image in the repository is read from the revision of the source.
const MarkdownImage = ({ src, alt, title }: { src?: string; alt?: string; title?: string }) => {
  const source = useContext(SourceContext)
  const file = source && src ? resolveReference(source.file, src) : undefined
  return source && file ? (
    <FileImage repoPath={source.repoPath} revision={source.revision} file={file} alt={alt} title={title} />
  ) : (
    <img src={src} alt={alt} title={title} />
  )
}

// components is not created in the render because the images are mounted again if the components are changed.
const components: Components = {
  // The diagram is not wrapped by pre.
  pre: ({ children }) =>
    isValidElement<{ className?: string }>(children) && children.props.className === 'language-mermaid' ? children : <pre>{children}</pre>,
  code: ({ className, children }) =>
    className === 'language-mermaid' ? <Mermaid code={String(children).replace(/\n$/, '')} /> : <code className={className}>{children}</code>,
  img: ({ src, alt, title }) => <MarkdownImage src={typeof src === 'string' ? src : undefined} alt={alt} title={title} />,
}

// Markdown renders GitHub Flavored Markdown. The code blocks of mermaid are rendered as the diagrams. The images referred
// by the relative path are shown only if source is given.
export const Markdown = ({ text, source }: { text: string; source?: MarkdownSource }) => (
  <SourceContext value={source}>
    <ReactMarkdown remarkPlugins={[remarkGfm]} components={components}>
      {text}
    </ReactMarkdown>
  </SourceContext>
)
