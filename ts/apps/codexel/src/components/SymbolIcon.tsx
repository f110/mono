import { Box } from '@mui/material'
import type { ReactNode } from 'react'

// The icons are the node icons of the new UI of IntelliJ Platform, which are used by the structure view of Go.
// Copyright 2000-2023 JetBrains s.r.o. and contributors. Use of this source code is governed by the Apache 2.0 license.
const circle = (fill: string, stroke: string) => <circle cx="8" cy="8" r="6.5" fill={fill} stroke={stroke} />
const letterF =
  'M7.25726 12H8.2744V7.32741H9.82869V6.43027H8.2744V5.48C8.2744 5.12 8.52012 4.87429 8.8744 4.87429H9.88012V4H8.77726C7.8744 4 7.25726 4.57143 7.25726 5.40571V6.43027H6.12012V7.32741H7.25726V12Z'

const typeIcon = (
  <>
    <path d="M1 8C1 4.13401 4.13401 1 8 1C11.866 1 15 4.13401 15 8C15 11.866 11.866 15 8 15C4.13401 15 1 11.866 1 8Z" fill="#E7EFFD" />
    <path
      fillRule="evenodd"
      clipRule="evenodd"
      d="M2 8C2 11.3137 4.68629 14 8 14C11.3137 14 14 11.3137 14 8C14 4.68629 11.3137 2 8 2C4.68629 2 2 4.68629 2 8ZM8 1C4.13401 1 1 4.13401 1 8C1 11.866 4.13401 15 8 15C11.866 15 15 11.866 15 8C15 4.13401 11.866 1 8 1Z"
      fill="#3574F0"
    />
    <path fillRule="evenodd" clipRule="evenodd" d="M7.5 6H5V5H11V6H8.5V12H7.5V6Z" fill="#3574F0" />
  </>
)

const icons: Record<string, ReactNode> = {
  struct: typeIcon,
  class: typeIcon,
  interface: (
    <>
      {circle('#F2FCF3', '#208A3C')}
      <path
        fillRule="evenodd"
        clipRule="evenodd"
        d="M10 4.5V5.5L8.5 5.5V10.5H10V11.5L8.5 11.5H7.5L6 11.5V10.5H7.5V5.5L6 5.5V4.5H7.5H8.5H10Z"
        fill="#208A3C"
      />
    </>
  ),
  method: (
    <>
      {circle('#FFF7F7', '#DB3B4B')}
      <path
        d="M10.0657 5.24573C9.25361 5.24573 8.636 5.6473 8.29593 6.31537C8.00368 5.64257 7.40552 5.24573 6.6071 5.24573C5.84915 5.24573 5.28147 5.60946 4.96189 6.24862V5.37188H4V10.7543H4.99869V7.59001C4.99869 6.68068 5.5138 6.10775 6.32852 6.10775C7.0749 6.10775 7.50591 6.61761 7.50591 7.43758V10.7543H8.49409V7.59001C8.49409 6.68068 9.01971 6.10775 9.82392 6.10775C10.5756 6.10775 11.0013 6.61761 11.0013 7.43758V10.7543H12V7.35874C12 6.07096 11.2168 5.24573 10.0657 5.24573Z"
        fill="#DB3B4B"
      />
    </>
  ),
  function: (
    <>
      {circle('#FFF7F7', '#DB3B4B')}
      <path d={letterF} fill="#DB3B4B" />
    </>
  ),
  field: (
    <>
      {circle('#FFF4EB', '#E66D17')}
      <path d={letterF} fill="#E66D17" />
    </>
  ),
  variable: (
    <>
      {circle('#FFF4EB', '#E66D17')}
      <path d="M7.5459 11.4H8.46582L10.8213 5.40002H9.79004L8.04395 10.1051L6.23926 5.40002H5.17871L7.5459 11.4Z" fill="#E66D17" />
    </>
  ),
  constant: (
    <>
      <path
        d="M0.586274 6.58573L6.58597 0.586031C7.36702 -0.195018 8.63335 -0.195019 9.4144 0.58603L15.4141 6.58573C16.1951 7.36678 16.1951 8.63311 15.4141 9.41416L9.4144 15.4139C8.63335 16.1949 7.36702 16.1949 6.58597 15.4139L0.586275 9.41416C-0.194773 8.63311 -0.194774 7.36678 0.586274 6.58573Z"
        fill="#FFF4EB"
      />
      <path
        fillRule="evenodd"
        clipRule="evenodd"
        d="M7.29308 1.29314L1.29338 7.29284C0.902857 7.68336 0.902858 8.31653 1.29338 8.70705L7.29308 14.7067C7.68361 15.0973 8.31677 15.0973 8.70729 14.7067L14.707 8.70705C15.0975 8.31652 15.0975 7.68336 14.707 7.29284L8.70729 1.29314C8.31677 0.902613 7.6836 0.902613 7.29308 1.29314ZM6.58597 0.586031L0.586274 6.58573C-0.194774 7.36678 -0.194773 8.63311 0.586275 9.41416L6.58597 15.4139C7.36702 16.1949 8.63335 16.1949 9.4144 15.4139L15.4141 9.41416C16.1951 8.63311 16.1951 7.36678 15.4141 6.58573L9.4144 0.58603C8.63335 -0.195019 7.36702 -0.195018 6.58597 0.586031Z"
        fill="#E66D17"
      />
      <path
        d="M8.1329 11.5C9.62185 11.5 10.8981 10.6008 11.2123 9.32459H10.1971C9.8829 10.0546 9.10459 10.5767 8.1329 10.5767C6.79381 10.5767 5.82696 9.50345 5.82696 8C5.82696 6.49655 6.79381 5.42334 8.1329 5.42334C9.10459 5.42334 9.8829 5.94544 10.1971 6.67541H11.2123C10.8981 5.39917 9.62185 4.5 8.1329 4.5C6.2137 4.5 4.7876 5.99378 4.7876 8C4.7876 10.0062 6.2137 11.5 8.1329 11.5Z"
        fill="#E66D17"
      />
    </>
  ),
}

// SymbolIcon shows the icon of kind, which is the name of SymbolKind of LSP. The space of the icon is kept for the kinds
// which gopls doesn't use for Go. The kind is shown as the tooltip.
export const SymbolIcon = ({ kind }: { kind: string }) => (
  <Box component="svg" viewBox="0 0 16 16" fill="none" sx={{ width: 16, height: 16, flexShrink: 0 }}>
    <title>{kind}</title>
    {icons[kind]}
  </Box>
)
