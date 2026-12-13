import type { ReactNode } from "react"

export type Workflow = {
  slug: "goals" | "factory" | "sessions" | "clients" | "models" | "workspace"
  title: string
  summary: string
  sections: { title: string; body: ReactNode }[]
  files: string[]
}
