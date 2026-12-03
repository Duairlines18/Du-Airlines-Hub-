/* Shared by Control Room publication checks and offline delivery QA. No writes. */
function workoutDeliveryIssues(blocks, library) {
  const issues = [];
  const normalize = value => String(value || '').toLowerCase().replace(/[^a-z0-9]+/g, ' ').trim();
  const exercises = Array.isArray(library) ? library : [];
  const byCode = new Map(exercises.map(exercise => [exercise.code, exercise]));
  const hasDemo = exercise => {
    if(!exercise || exercise.active===false)return false;
    const url=String(exercise.video_url || exercise.videoUrl || '').trim();
    if(!url)return /^[A-Za-z0-9_-]{11}$/.test(exercise.video_id || exercise.videoId || '');
    return /^https:\/\/(((www\.|m\.)?youtube\.com|(www\.)?youtube-nocookie\.com)\/(watch\?([^#]*&)?v=[A-Za-z0-9_-]{11}(&[^#]*)?|((shorts|embed)\/[A-Za-z0-9_-]{11}\/?)(\?[^#]*)?)|(www\.)?youtu\.be\/[A-Za-z0-9_-]{11}\/?(\?[^#]*)?)(#.*)?$/i.test(url);
  };
  for (const block of blocks) {
    const content = block?.content || {}, label = block.title || 'Workout';
    const prescriptions = Array.isArray(content.prescriptions) ? content.prescriptions : [];
    const items = Array.isArray(content.items) ? content.items : [];
    const links = Array.isArray(content.video_links) ? content.video_links : [];
    for (const [index, prescription] of prescriptions.entries()) {
      if (!prescription?.exerciseCode && typeof prescription?.instruction === 'string' && prescription.instruction.trim()) continue;
      if (!prescription?.exerciseCode || !String(prescription.dosage || '').trim()) issues.push(label + ': dosage/exercise missing at row ' + (index + 1));
      for (const code of [prescription?.exerciseCode, prescription?.alternativeExerciseCode].filter(Boolean)) {
        if (!hasDemo(byCode.get(code))) issues.push(label + ': approved active demo missing for ' + code);
      }
    }
    for (const code of (Array.isArray(content.exerciseCodes) ? content.exerciseCodes : [])) {
      if (!hasDemo(byCode.get(code))) issues.push(label + ': approved active demo missing for ' + code);
    }
    for (const link of links) {
      if (!Number.isInteger(link?.item_index) || link.item_index < 0 || (Array.isArray(content.items) ? typeof items[link.item_index] !== 'string' : !prescriptions[link.item_index]?.exerciseCode)) {
        issues.push(label + ': demo points to a missing instruction row'); continue;
      }
      const matches = exercises.filter(exercise => (exercise.name || exercise.title) === link.exercise && exercise.active !== false);
      if (matches.length !== 1) issues.push(label + ': ambiguous or unknown demo identity for ' + link.exercise);
      else {
        const selected = matches[0];
        if (!hasDemo(selected)) issues.push(label + ': approved active demo missing for ' + link.exercise);
        const storedUrl = String(link.video_url || '').trim();
        const canonicalUrl = String(selected.video_url || selected.videoUrl || '').trim();
        if (storedUrl && canonicalUrl && storedUrl !== canonicalUrl)
          issues.push(label + ': stale or incorrect demo URL for ' + link.exercise);
        // Text rows and structured prescriptions can have different ordering.
        // Compare by index only when the block explicitly declares aligned rows.
        const aligned = !Array.isArray(content.items) || content.videoLinksAlignWithPrescriptions === true && items.length === prescriptions.length;
        const expected = aligned ? prescriptions[link.item_index]?.exerciseCode : null;
        if (expected && selected.code !== expected)
          issues.push(label + ': demo does not match prescribed exercise code at row ' + (link.item_index + 1));
      }
    }
    for (const [index, item] of items.entries()) {
      if (typeof item !== 'string' || !item.trim()) {issues.push(label + ': empty instruction row ' + (index + 1)); continue;}
      // Only require mappings for recognized prescribed movements. Runs/rest/notes
      // do not acquire unrelated demos through substring matching.
      const text = ' ' + normalize(item) + ' ';
      const movement = [...exercises].sort((a,b) => normalize(b.name || b.title).length - normalize(a.name || a.title).length).find(exercise => {
        const name = normalize(exercise.name || exercise.title);
        return name && (text.startsWith(' ' + name + ' ') || new RegExp('^\\s*\\d+(?:\\s+[x×]\\s*\\d+)?\\s+' + name.replace(/[.*+?^${}()|[\]\\]/g, '\\$&') + '\\b', 'i').test(item));
      });
      if (movement && !prescriptions.length && !links.some(link => link.item_index === index && link.exercise === (movement.name || movement.title))) issues.push(label + ': reviewed demo selection missing at row ' + (index + 1));
      if (content.requiresDemo === true && !links.some(link => link.item_index === index)) issues.push(label + ': required demo missing at row ' + (index + 1));
    }
  }
  return [...new Set(issues)];
}
