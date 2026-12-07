import type { ReactNode } from "react"

export type Workflow = {
  slug: string
  title: string
  summary: string
  sections: { title: string; body: ReactNode }[]
  files: string[]
}
