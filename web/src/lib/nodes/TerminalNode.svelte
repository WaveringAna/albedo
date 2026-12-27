<script lang="ts">
  import type { Job } from '../api';
  import type { TerminalWindow, WindowProps } from '../board/board.svelte';
  import { headline } from '../runtime/jobs.svelte';
  import { sessions } from '../sessions/sessions.svelte';
  import TerminalView from '../views/TerminalView.svelte';
  import WindowFrame from './WindowFrame.svelte';

  // A background job's output beside the chat that started it, following
  // the job while it runs.
  let { id, data, selected }: WindowProps<TerminalWindow> = $props();
  const session = $derived(sessions.byId.get(data.sessionId));
  let job = $state<Job | null>(null);
  const title = $derived(
    sessions.mesh.title(
      data.sessionId,
      job ? headline(job.command, job.kind) : session?.name,
    ),
  );
</script>

<WindowFrame
  {id}
  selected={!!selected}
  title="{job?.kind === 'cell' ? 'python' : 'terminal'} · {title}"
>
  <TerminalView
    sessionId={data.sessionId}
    jobId={data.job}
    onjob={(found) => (job = found)}
  />
</WindowFrame>
