<!-- A wavy line across a list with a word in it: what follows is apart from
     what came before. The word says how; the wave only draws the eye. -->
<script lang="ts">
  let { label }: { label: string } = $props();
</script>

<div class="separator" role="separator" aria-label={label}>
  <span aria-hidden="true">{label}</span>
</div>

<style>
  .separator {
    display: flex;
    align-items: center;
    gap: var(--space-5);
    color: var(--accent);
    font-size: calc(var(--type-sm) * var(--ui-scale));
    line-height: 1.4;
    user-select: none;
  }
  .separator::before,
  .separator::after {
    flex: 1;
    height: 5px;
    background: currentColor;
    content: '';
    opacity: 0.7;
    mask: url("data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' width='16' height='5' fill='none' stroke='%23000'%3E%3Cpath d='M-8 2.5Q-4 5.5 0 2.5T8 2.5T16 2.5T24 2.5' /%3E%3C/svg%3E")
      0 50% / 16px 5px repeat-x;
  }
</style>
