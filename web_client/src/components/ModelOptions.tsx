import type { modelTargets } from '../api/optionalModels';

export function ModelOptions({
  choices,
  indexed = false,
  warnings,
}: {
  choices: ReturnType<typeof modelTargets>;
  indexed?: boolean;
  warnings?: ReadonlyMap<string, string>;
}) {
  const groups = new Map<string, { name: string; options: React.ReactNode[] }>();
  choices.forEach((choice, index) => {
    const group = groups.get(choice.providerId) ?? { name: choice.group, options: [] };
    group.options.push(
      <option key={choice.id} value={indexed ? index : choice.id} title={warnings?.get(choice.id)}>
        {choice.label}
        {warnings?.has(choice.id) && ' · 窗口不足'}
      </option>,
    );
    groups.set(choice.providerId, group);
  });
  return [...groups].map(([id, { name, options }]) => (
    <optgroup key={id} label={name}>
      {options}
    </optgroup>
  ));
}
