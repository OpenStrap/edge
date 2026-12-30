// Which drawing shows which exercise: Edge exercise key -> Workout Guide slug.
//
// Matched by hand, by looking at both poses. No drawing beats a wrong one, so
// an exercise whose grip, stance, support or load position differs from the
// artwork is left out and keeps its pictogram. Upstream names are not enough:
// "cable-standing-hip-adduction" draws an abduction, "machine-glute-kickback" a
// cable, "assisted-dip" the seated dip machine, and "shrimp-squat" a held-on
// squat with the free leg in front.
//
// The one exception is the equipment itself, when the movement is the same:
// the straight-bar barbell curl uses the EZ-bar curl drawing, the handstand
// push-up is drawn on push-up handles, the dragon flag on a stand, the crunch
// with the feet on a bench and the calf raise holding on to bars.
//
// Plain Dart, because tool/update_exercise_drawings.dart reads it too. Run that
// tool after changing the table.

const exerciseDrawingDir = 'assets/exercise_drawings';

/// Drawn as one still pose: a hold has no second position to loop to, and the
/// other upstream frame drops the knees.
const _holds = {'plank'};

/// The upstream frames that ship for [slug]. 1 and 3 are the two ends of the
/// movement; 2 is halfway and often traced with a heavier line.
List<int> exerciseDrawingFrames(String slug) =>
    _holds.contains(slug) ? const [1] : const [1, 3];

String exerciseDrawingAsset(String slug, int frame) =>
    '$exerciseDrawingDir/$slug-$frame.svg';

const exerciseDrawings = <String, String>{
  'bench_press': 'bench-press',
  'incline_db_press': 'incline-dumbbell-press',
  'cable_fly': 'cable-fly',
  'push_up': 'push-up',
  'overhead_press': 'overhead-press',
  'triceps_pushdown': 'tricep-pushdown',
  'overhead_extension': 'overhead-tricep-extension',
  'barbell_row': 'barbell-row',
  'lat_pulldown': 'lat-pulldown',
  'pull_up': 'pull-up',
  'barbell_curl': 'ez-bar-curl',
  'back_squat': 'squat',
  'front_squat': 'front-squat',
  'deadlift': 'deadlift',
  'romanian_deadlift': 'romanian-deadlift',
  'hip_thrust': 'hip-thrust',
  'leg_press': 'leg-press',
  'plank': 'plank',
  'hanging_leg_raise': 'hanging-leg-raise',
  'dip': 'dip',
  'handstand_push_up': 'handstand-push-up',
  'pike_push_up': 'pike-push-up',
  'diamond_push_up': 'diamond-push-up',
  'decline_push_up': 'decline-push-up',
  'archer_push_up': 'archer-push-up',
  'bench_dip': 'bench-dip',
  'chin_up': 'chin-up',
  'inverted_row': 'inverted-row',
  'bodyweight_squat': 'bodyweight-squat',
  'jump_squat': 'jump-squat',
  'pistol_squat': 'pistol-squat',
  'nordic_curl': 'nordic-hamstring-curl',
  'dragon_flag': 'dragon-flag',
  'v_up': 'v-up',
  'incline_push_up': 'incline-push-up',
  'knee_push_up': 'knee-push-up',
  'wide_push_up': 'wide-push-up',
  'superman': 'superman',
  'lunge': 'forward-lunge',
  'lateral_lunge': 'lateral-lunge',
  'glute_bridge': 'glute-bridge',
  'single_leg_glute_bridge': 'single-leg-glute-bridge',
  'calf_raise': 'calf-raise',
  'crunch': 'crunch',
  'reverse_crunch': 'reverse-crunch',
  'bicycle_crunch': 'bicycle-crunch',
  'lying_leg_raise': 'lying-leg-raise',
  'hanging_knee_raise': 'hanging-knee-raise',
  'burpee': 'burpee',
  // 2 Handed Kettlebell Swing
  'wger:1b020b3a-3732-4c7e-92fd-a0cec90ed69b': 'kettlebell-swing',
  // Belt Squat
  'wger:e9f3446f-ca98-4bf2-817c-0dacd123cecd': 'belt-squat',
  // Bench Press Narrow Grip
  'wger:3db63138-a047-4a4d-b616-1a0b7dfca105': 'close-grip-bench-press',
  // Benchpress Dumbbells
  'wger:28321cf3-70e6-48a4-ade1-d11382180cb3': 'dumbbell-bench-press',
  // Bent Over Dumbbell Rows (Single Arm)
  'wger:94a5c406-7bcd-47f3-9687-bdf92a763932': 'one-arm-dumbbell-row',
  // Bent Over Dumbbell Rows (Two Arms)
  'wger:3642933c-d078-4fb6-a544-d1772fa0cc9d': 'dumbbell-bent-over-row',
  // Bent-Over Dumbbell Triceps Extension
  'wger:563203ce-1867-4376-aa7f-a0356808c0ae': 'tricep-kickback',
  // Bent-over Lateral Raises
  'wger:6f79b381-98a4-40d5-8a45-3bb0558be6fe': 'bent-over-rear-delt-raise',
  // Biceps Curls With SZ-bar
  'wger:42227131-9b1e-4220-b082-c523f0651057': 'ez-bar-curl',
  // Bulgarian Squat with Dumbbells
  'wger:60d2c34b-43a1-48a3-b43b-160e4c0157f2': 'bulgarian-split-squat',
  // Butterfly
  'wger:99449eae-0eae-44ab-a57f-fc094bbdda13': 'pec-deck',
  // Butterfly Reverse
  'wger:a6605e9c-887d-45e0-8282-617a8ec5fea2': 'reverse-pec-deck',
  // Cable Cross-over
  'wger:b16e3e5d-8401-4d2b-919c-15b536f9ec5e': 'cable-fly',
  // Cable Curls
  'wger:479ef6f0-5274-4da7-b5ad-67528ff3c8fd': 'cable-curl',
  // Cable glute extension
  'wger:19a9f67b-60f5-4367-9134-b805f3e73956': 'cable-kickback',
  // Cable pull through
  'wger:821e289e-bd39-4410-b436-6f2a43bc3649': 'cable-pull-through',
  // Cable Rear Delt Fly
  'wger:5d244235-cd56-472a-876e-6e530a899ef2': 'cable-rear-delt-fly',
  // Cable Woodchoppers
  'wger:c867836d-2929-4977-b23c-014bc21ec08d': 'cable-woodchop',
  // Calf Press Using Leg Press Machine
  'wger:0d79f259-3b28-4258-8a08-cffec062a710': 'leg-press-calf-raise',
  // Close-grip Lat Pull Down
  'wger:63fbb8e5-6ebc-4def-8844-3e65e097213b': 'close-grip-lat-pulldown',
  // Decline Bench Press Barbell
  'wger:bcd801f0-9a38-4615-a91c-900153c8c234': 'decline-bench-press',
  // Decline Bench Press Dumbbell
  'wger:dda69c96-62d4-4690-aa07-a4a0f6ceb63a': 'decline-dumbbell-press',
  // Dumbbell Bent-Over Reverse Fly
  'wger:0f648dbf-9ddc-44d9-a10c-1aa97537ea91': 'rear-delt-fly',
  // Dumbbell Concentration Curl
  'wger:46e0f60c-fdc0-489a-82e4-a5b7476a5c21': 'concentration-curl',
  // Dumbbell Curl
  'wger:99846da5-5dc8-4de1-ba55-ae2b4c03c30d': 'bicep-curl',
  // Dumbbell Goblet Squat
  'wger:b7c6a444-90ea-4f5b-9fea-748311606eaa': 'goblet-squat',
  // Dumbbell Hip Thrust
  'wger:af77220c-098c-47c2-9f8c-92a651998903': 'dumbbell-hip-thrust',
  // Dumbbell Incline Curl
  'wger:43e85cb8-51d0-4892-b1bf-80a3cb111ff6': 'incline-dumbbell-curl',
  // Dumbbell Lateral Raise
  'wger:c8b182c3-9dfd-40ca-87b2-ef25f19aa181': 'lateral-raise',
  // Dumbbell Lunges Walking
  'wger:dcc6e237-a8bb-4eca-bbc5-7fb852636f6a': 'walking-lunge',
  // Dumbbell Rear Lunge
  'wger:75e34967-b0ec-40d5-811e-b474b234a7a9': 'reverse-lunge',
  // Dumbbell Romanian Deadlift
  'wger:65d12ecf-54b8-466d-a412-e55c396cad69': 'dumbbell-romanian-deadlift',
  // Dumbbell Side Bend
  'wger:3e9b3bb0-7958-4836-89a5-ed0c5f7eeb03': 'dumbbell-side-bend',
  // Dumbbell Split Squat
  'wger:8a3e08ab-4e97-4aee-897a-60d8693b9b43': 'split-squat',
  // Dumbbell sumo deadlift
  'wger:0c30c543-e2cc-499b-bc31-8c28db445ed2': 'dumbbell-sumo-deadlift',
  // Facepull
  'wger:d7a418d4-d0cb-4f85-8a7c-1e9d97152cbd': 'face-pull',
  // Fly With Dumbbells
  'wger:95d226ad-3bf7-4cd6-aa64-2f26b526d8b6': 'dumbbell-fly',
  // Front Raises
  'wger:9c35594c-bbcc-4656-bdcb-376814c90e96': 'front-raise',
  // Hack Squats
  'wger:f462df26-3264-48c2-b5aa-2374d0670c24': 'hack-squat',
  // Hammer Curls
  'wger:c0d9fe98-f4fe-49f3-8037-05e1984e7d2d': 'hammer-curl',
  // Hammercurls on Cable
  'wger:04365177-e078-489b-983a-8ac61b7346f1': 'rope-hammer-curl',
  // Incline Bench Press - Barbell
  'wger:275fb49f-975c-4d6e-9d63-2c86ed740f40': 'incline-bench-press',
  // Kettlebell One Legged Deadlift
  'wger:20b17b71-6d91-4b56-978a-04b7f94c04cc': 'single-leg-romanian-deadlift',
  // Landmine press
  'wger:91c47c8b-6290-4885-8921-df9aa7958c00': 'landmine-press',
  // Leg Curls (laying)
  'wger:3bc8b411-a28d-4e1c-a6d1-769e18fe9881': 'lying-leg-curl',
  // Leg Curls (sitting)
  'wger:440a5184-de58-4a86-a7ba-76ddeafaa855': 'seated-leg-curl',
  // Leg Extension
  'wger:62170477-90ec-463c-907e-9e523abc0a15': 'leg-extension',
  // Lying Triceps Extensions
  'wger:8a356e9a-0058-4f60-b8d7-89147c3c371f': 'skull-crusher',
  // Machine chest fly
  'wger:1e827ef8-0a01-4b26-9e26-eff9d200acca': 'pec-deck',
  // Machine Chest Press
  'wger:fc9d4980-c6a1-4786-b982-7ff56ca773f9': 'machine-chest-press',
  // Machine Dip or Triceps Extension
  'wger:b1eed626-112f-401c-a61d-bfe168fdedc7': 'assisted-dip',
  // Machine Hip Abduction
  'wger:b5726562-82ed-451a-89d8-8c8b13c5019a': 'hip-abduction-machine',
  // Machine Lat Pulldown
  'wger:e6bf0364-ccce-4053-afe1-eef206a50291': 'lat-pulldown',
  // Machine Lateral Raise
  'wger:3d2adf99-8fe9-45cb-b669-c5b18242e282': 'machine-lateral-raise',
  // Machine Seated Calf Raise
  'wger:8aae635b-cb15-4129-bc09-6951fa376274': 'seated-calf-raise',
  // Meadows Row
  'wger:28b65190-cae2-4d15-8f4e-dde0d9cc4d4b': 'meadows-row',
  // Neutral Grip Lat Pulldown
  'wger:3cad7b92-a16b-45dc-a53e-d6a01a158f8e': 'close-grip-lat-pulldown',
  // Overhead Cable Tricep Extension
  'wger:f2e17c8d-7285-4fd5-bfe8-26f407802850': 'overhead-tricep-extension',
  // Pause Bench
  'wger:6441ff9e-037e-48d9-8800-67b430dc8e37': 'bench-press',
  // Paused Squats
  'wger:a4c97a23-f044-4095-a041-94d92ffe44bd': 'squat',
  // Pendelay Rows
  'wger:748e9635-7958-4a41-b1ed-93de74c7ef72': 'pendlay-row',
  // Preacher Curls
  'wger:dd52fb99-9426-4a78-b446-20a8e3e4ec47': 'preacher-curl',
  // Pull Ups on Machine
  'wger:7f834f07-fa7b-46b6-8ffa-45930b0602db': 'assisted-pull-up',
  // Reverse Curl
  'wger:2cd5e3c6-a8c0-456a-ab47-5e7b3a435407': 'reverse-curl',
  // Seated Cable Row
  'wger:0ecfec6f-5d0f-4e8a-8d37-f6203a8923b8': 'seated-row',
  // Seated Row (Machine)
  'wger:9bcc7b4f-4172-4db7-be95-d7b659c486f5': 'machine-row',
  // Shoulder Press, Dumbbells
  'wger:87affa4b-395b-437c-9581-2bd20ea5aa7c': 'seated-dumbbell-press',
  // Seated Triceps Press
  'wger:cc5bf1a3-29b5-4c5a-8600-5e35c79ab4bf': 'dumbbell-overhead-tricep-extension',
  // Shoulder Press, on Machine
  'wger:5912d7ed-6a0e-4b4c-b30a-fc9f3f890fc1': 'machine-shoulder-press',
  // Shrugs, Barbells
  'wger:270e108d-3cd2-45a9-807b-c357317eb15c': 'shrug',
  // Shrugs, Dumbbells
  'wger:72a945ec-3a7f-424b-9a05-1616ef7dce91': 'dumbbell-shrug',
  // Single-Leg Deadlift with Dumbbell
  'wger:a630de17-9170-434c-b486-96a6b8705506': 'single-leg-romanian-deadlift',
  // Skullcrusher Dumbbells
  'wger:893c07ea-2e24-49b6-92e4-d0033eedec62': 'dumbbell-skull-crusher',
  // Skullcrusher SZ-bar
  'wger:95a7e546-e8f8-4521-a76b-983d94161b25': 'skull-crusher',
  // Smith Machine Split Squat
  'wger:b382dcb2-60a8-412d-b0ee-6afe9c9f36d7': 'smith-machine-split-squat',
  // Smith machine squat
  'wger:f3ef220b-a070-449c-a463-876d30cd9b14': 'smith-machine-squat',
  // Straight-arm Pull Down (bar Attachment)
  'wger:0f5fc602-afb6-4500-87da-f115f3ef3f47': 'straight-arm-pulldown',
  // T-Bar row
  'wger:1eeccede-29c5-4f38-9ba7-d77c7c47993d': 't-bar-row',
  // Tricep Dumbbell Kickback
  'wger:5915fabe-c941-4dac-b196-bc4e8c7ce57b': 'tricep-kickback',
  // Tricep Rope Pushdowns
  'wger:fc608f0e-d754-4911-ae59-8856952e7064': 'rope-tricep-pushdown',
  // Triceps Overhead (Dumbbell)
  'wger:19133a0d-e6b2-4d57-8a84-8aac3d962a99': 'dumbbell-overhead-tricep-extension',
  // Upright Row, SZ-bar
  'wger:5d40c67d-be59-4092-9c9c-301ca5310e2b': 'upright-row',
  // Weighted Crunch
  'wger:8d333b94-148c-48f8-9154-8b13279500d1': 'weighted-crunch',
  // Weighted push-ups
  'wger:37abbe32-2fab-4818-8355-fffcff2dc3e3': 'weighted-push-up',
  // Weighted Step-ups
  'wger:591992cb-48ee-4b39-b790-e05b4a2c11e3': 'step-up',
  // Wide-grip Pulldown
  'wger:55b9d286-c4cc-4a29-97ad-58cb13c2bb7e': 'wide-grip-lat-pulldown',
};
