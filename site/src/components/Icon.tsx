const paths = {
  enter: "M20 5v10H4m6-6-6 6 6 6",
  file: "M5 2h9l5 5v15H5zM14 2v6h5M9 12h6M9 16h5",
  copy: "M8 8h12v13H8zM4 16H3V3h12v1",
  check: "m4 12 5 5 11-11",
  arrow: "M4 12h16m-7-7 7 7-7 7",
  diagonal: "M5 19 19 5M6 5h13v13",
  book: "M12 6Q8 3 2 5v14q6-2 10 1 4-3 10-1V5q-6-2-10 1v14",
  terminal: "m4 5 7 7-7 7m9 0h7",
  replay: "M3 4v6h6M3.5 10a9 9 0 1 1 2 8",
  goals: "M21 11v1a9 9 0 1 1-6-8.5M17 12a5 5 0 1 1-5-5m0 5 5-5m0 0V4l3-3v3h3l-3 3z",
  factory: "M9 3h6v5H9zM2 16h7v5H2zm13 0h7v5h-7zM12 8v4m-6.5 4v-4h13v4",
  sessions: "M8 5a2.5 2.5 0 1 1-5 0 2.5 2.5 0 1 1 5 0zm0 14a2.5 2.5 0 1 1-5 0 2.5 2.5 0 1 1 5 0zM21 5a2.5 2.5 0 1 1-5 0 2.5 2.5 0 1 1 5 0zM5.5 7.5v9c0-6 13-1 13-9",
  clients: "M4 4h16q2 0 2 2v12q0 2-2 2H4q-2 0-2-2V6q0-2 2-2zm3 5 3 3-3 3m6 0h4",
  models: "m12 2 10 5-10 5L2 7zM2 12l10 5 10-5M2 17l10 5 10-5",
  workspace: "M2 18V6q0-2 2-2h5l3 3h8q2 0 2 2v9q0 2-2 2H4q-2 0-2-2zm7-4 2 2 4-4",
}

export function Icon({ name, size = 18 }: { name: keyof typeof paths; size?: number }) {
  return (
    <svg aria-hidden="true" width={size} height={size} viewBox="0 0 24 24" fill="none" stroke="currentColor"
      strokeWidth="1.8" strokeLinecap="round" strokeLinejoin="round">
      <path d={paths[name]} />
    </svg>
  )
}
