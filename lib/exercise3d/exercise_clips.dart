// Which 3D clip shows which exercise: Edge exercise key -> clip name, and how
// hard each muscle group of the clip works, in percent.
//
// Matched by hand and checked by looking at every clip. No clip beats a wrong
// one, so an exercise whose grip, stance, support or load differs is left out
// and keeps its drawing. Also left out: clips with known mistakes in the form
// (deadlift, deficit and dumbbell deadlift, snatch, chest-supported row,
// dumbbell upright row).

const Map<String, (String, List<int>)> exerciseClips = {
  'bench_press': ('barbell-bench-press', [100, 60, 60]),
  'incline_db_press': ('dumbbell-incline-bench-press', [90, 80, 60]),
  'cable_fly': ('cable-pec-fly', [100, 50]),
  'push_up': ('push-up', [100, 80, 70, 40]),
  'overhead_press': ('barbell-overhead-press', [100, 70, 70, 30]),
  'triceps_pushdown': ('cable-bar-pushdown', [100, 25]),
  'barbell_row': ('barbell-bent-over-row', [100, 90, 60, 60, 50, 40]),
  'lat_pulldown': ('lat-pulldown', [100, 70, 60, 40, 40, 30]),
  'pull_up': ('pull-ups', [100, 80, 70, 40, 50, 30]),
  'barbell_curl': ('barbell-curl', [100, 50]),
  'back_squat': ('barbell-squat', [100, 90, 50, 40, 35]),
  'front_squat': ('front-squat', [100, 80, 40, 40, 35]),
  'romanian_deadlift': ('barbell-romanian-deadlift', [100, 90, 65, 40, 35, 30]),
  'hip_thrust': ('barbell-hip-thrust', [100, 70, 30, 30]),
  'leg_press': ('machine-leg-press', [100, 80, 40, 35]),
  'plank': ('front-plank-on-elbows', [100, 40, 30, 30]),
  'hanging_leg_raise': ('hanging-leg-raise', [100, 90, 30]),
  'wger:1b020b3a-3732-4c7e-92fd-a0cec90ed69b': ('kettlebell-swing', [100, 95, 60, 50, 40, 40]), // 2 Handed Kettlebell Swing
  'wger:eb9476ac-2c00-4f49-a40f-f81682161a75': ('alternating-hammer-curl', [90, 80]), // Alternating dumbbell hammer curl
  'wger:f24cb758-9c0d-42d4-ad9e-6025c527dd13': ('arnold-press', [100, 70, 70, 30]), // Arnold Shoulder Press
  'wger:dae6f6ed-9408-4e62-a59a-1a33f4e8ab36': ('barbell-hack-squat', [100, 80, 40, 40, 30]), // Barbell Hack Squats
  'wger:04e7d7e4-f8d2-406d-97df-3df3bceec22c': ('alternating-barbell-forward-lunges', [100, 90, 45, 40, 30]), // Barbell Lunges Standing
  'wger:072a9fa8-1028-47b3-b958-d8052c6b8661': ('barbell-walking-lunge', [100, 90, 45, 40, 30]), // Barbell Lunges Walking
  'wger:3c2b5e2d-bd9d-43e8-8b5f-e6363331faa1': ('underhand-barbell-row', [100, 90, 80, 50, 40]), // Barbell Row (Underhand)
  'wger:928eeae3-d849-4605-a470-048ca259a8c5': ('barbell-reverse-lunge', [100, 90, 45, 40, 30]), // Barbell Step Back Lunge
  'wger:cfb6a754-57be-431b-b8d0-d9963120bd5a': ('barbell-wrist-curl', [100]), // Barbell Wrist Curl
  'wger:06968051-a818-489c-9fbb-ddb94a001245': ('bayesian-curl', [100, 50]), // Bayesian Curl
  'wger:e9f3446f-ca98-4bf2-817c-0dacd123cecd': ('belt-squat', [100, 80, 50, 30]), // Belt Squat
  'wger:3db63138-a047-4a4d-b616-1a0b7dfca105': ('barbell-close-grip-bench-press', [100, 70, 50]), // Bench Press Narrow Grip
  'wger:28321cf3-70e6-48a4-ade1-d11382180cb3': ('dumbbell-bench-press', [100, 60, 60]), // Benchpress Dumbbells
  'wger:94a5c406-7bcd-47f3-9687-bdf92a763932': ('dumbbell-single-arm-row', [100, 90, 60, 60, 50, 40]), // Bent Over Dumbbell Rows (Single Arm)
  'wger:3642933c-d078-4fb6-a544-d1772fa0cc9d': ('dumbbell-row-bilateral', [100, 90, 60, 60, 50, 40]), // Bent Over Dumbbell Rows (Two Arms)
  'wger:563203ce-1867-4376-aa7f-a0356808c0ae': ('dumbbell-tricep-kickback', [100, 30]), // Bent-Over Dumbbell Triceps Extension
  'wger:60d2c34b-43a1-48a3-b43b-160e4c0157f2': ('dumbbell-bulgarian-split-squat', [100, 90, 45, 40, 30, 30]), // Bulgarian Squat with Dumbbells
  'wger:99449eae-0eae-44ab-a57f-fc094bbdda13': ('machine-pec-fly', [100, 50]), // Butterfly
  'wger:a6605e9c-887d-45e0-8282-617a8ec5fea2': ('reverse-pec-deck', [100, 70, 40]), // Butterfly Reverse
  'wger:b16e3e5d-8401-4d2b-919c-15b536f9ec5e': ('cable-pec-fly', [100, 50]), // Cable Cross-over
  'wger:479ef6f0-5274-4da7-b5ad-67528ff3c8fd': ('cable-bar-curl', [100, 50]), // Cable Curls
  'wger:ae695660-7cee-4601-8241-edd3e2a6d896': ('cable-high-to-low-fly', [100, 40]), // Cable Fly Lower Chest
  'wger:b16a28c4-40bf-42d4-94b3-bf3f56fab743': ('cable-low-to-high-fly', [90, 80]), // Cable Fly Upper Chest
  'wger:6e03ecb3-6bfe-4b34-be9d-e5c33e820cc6': ('cable-front-raise', [100, 40, 30]), // Cable Front Raise with a small bar
  'wger:19a9f67b-60f5-4367-9134-b805f3e73956': ('cable-kickback', [100, 60]), // Cable glute extension
  'wger:81942f3d-d92c-431c-b9d0-0da12918d1e4': ('cable-low-single-arm-lateral-raise', [100, 40, 40]), // Cable Lateral Raises (Single Arm)
  'wger:821e289e-bd39-4410-b436-6f2a43bc3649': ('cable-pull-through', [100, 90, 50]), // Cable pull through
  'wger:5d244235-cd56-472a-876e-6e530a899ef2': ('cable-crossover-rear-delt-fly', [100, 70, 40, 40]), // Cable Rear Delt Fly
  'wger:1ea73578-08a5-4f3e-9255-3c58b29b170d': ('cable-tricep-kickback', [100, 30]), // Cable Tricep Kickback
  'wger:c867836d-2929-4977-b23c-014bc21ec08d': ('cable-wood-chopper', [100, 90, 40, 30]), // Cable Woodchoppers
  'wger:0d79f259-3b28-4258-8a08-cffec062a710': ('calf-press', [100]), // Calf Press Using Leg Press Machine
  'wger:8c509754-c86f-4c1b-bfa9-29c906ffc409': ('barbell-clean-and-jerk', [100, 90, 70, 80, 50, 50, 40, 60, 60, 40]), // Clean and Jerk OL
  'wger:2a125f64-1d10-4926-95ad-33a48e61b3d6': ('barbell-clean-and-press', [100, 90, 70, 80, 50, 50, 40, 60, 60, 40]), // Clean and Press
  'wger:4eb41bfb-cbeb-4683-b9c6-902ee7e028e0': ('narrow-pulldown', [100, 80, 70, 40]), // Close-grip supinated lat pulldown
  'wger:401989e0-64c3-459d-bc47-2c171ab4f41d': ('machine-crunch', [100, 30]), // Crunches on Machine
  'wger:29175281-afaf-4ffd-85e8-cfc38493e304': ('kneeling-cable-crunch', [100, 30]), // Crunches With Cable
  'wger:bcd801f0-9a38-4615-a91c-900153c8c234': ('decline-barbell-bench-press', [100, 60, 40]), // Decline Bench Press Barbell
  'wger:dda69c96-62d4-4690-aa07-a4a0f6ceb63a': ('dumbbell-decline-bench-press', [100, 60, 40]), // Decline Bench Press Dumbbell
  'wger:fe249e2f-5856-420f-8a34-1b02c7fde141': ('double-kettlebell-clean-and-press', [100, 80, 70, 70, 70, 60, 50]), // Double Kettlebell Clean and Press
  'wger:0f648dbf-9ddc-44d9-a10c-1aa97537ea91': ('dumbbell-rear-delt-fly', [100, 70, 40, 40]), // Dumbbell Bent-Over Reverse Fly
  'wger:46e0f60c-fdc0-489a-82e4-a5b7476a5c21': ('dumbbell-concentration-curl', [100, 50]), // Dumbbell Concentration Curl
  'wger:99846da5-5dc8-4de1-ba55-ae2b4c03c30d': ('dumbbell-curl', [100, 50]), // Dumbbell Curl
  'wger:e4966cb8-9089-4595-9c78-99a27821e6ff': ('floor-press', [100, 90, 50]), // Dumbbell Floor Press
  'wger:4621b41f-0d32-4033-acff-dc079c792606': ('dumbbell-front-squat', [100, 80, 40, 40]), // Dumbbell Front Squat
  'wger:b7c6a444-90ea-4f5b-9fea-748311606eaa': ('dumbbell-goblet-squat', [100, 85, 50, 35]), // Dumbbell Goblet Squat
  'wger:43e85cb8-51d0-4892-b1bf-80a3cb111ff6': ('dumbbell-incline-curl', [100, 50]), // Dumbbell Incline Curl
  'wger:c8b182c3-9dfd-40ca-87b2-ef25f19aa181': ('dumbbell-lateral-raise', [100, 40, 40]), // Dumbbell Lateral Raise
  'wger:2f1a2707-e7ff-46ac-9112-3e31e6e961ee': ('dumbbell-alternating-forward-lunge', [100, 90, 45, 40, 30, 30]), // Dumbbell Lunges Standing
  'wger:dcc6e237-a8bb-4eca-bbc5-7fb852636f6a': ('dumbbell-walking-lunges', [100, 90, 45, 40, 30, 30]), // Dumbbell Lunges Walking
  'wger:75e34967-b0ec-40d5-811e-b474b234a7a9': ('dumbbell-reverse-lunge', [100, 90, 45, 40, 30, 30]), // Dumbbell Rear Lunge
  'wger:3e9b3bb0-7958-4836-89a5-ed0c5f7eeb03': ('dumbbell-side-bend', [100, 50, 30]), // Dumbbell Side Bend
  'wger:7cc24acf-3fc9-4d14-a461-cd00d1d18f0e': ('dumbbell-single-leg-hip-thrust', [100, 80, 40]), // Dumbbell Single-leg Hip Thrust
  'wger:51fe0871-1390-4755-bd04-01a93e32f533': ('single-arm-dumbbell-snatch', [100, 80, 80, 70, 70, 60, 40]), // dumbbell snatch
  'wger:2affa71f-7308-4448-af57-dc44b424090e': ('tate-press', [100, 40]), // Dumbell Tate Press
  'wger:d7a418d4-d0cb-4f85-8a7c-1e9d97152cbd': ('cable-rope-face-pulls', [100, 80, 70, 30]), // Facepull
  'wger:95d226ad-3bf7-4cd6-aa64-2f26b526d8b6': ('dumbbell-chest-fly', [100, 50, 25]), // Fly With Dumbbells
  'wger:55d0a5ec-b147-40c3-aa77-314e61c93689': ('dumbbell-decline-chest-fly', [100, 50, 25]), // Fly With Dumbbells, Decline Bench
  'wger:9c35594c-bbcc-4656-bdcb-376814c90e96': ('dumbbell-front-raise', [100, 40, 30]), // Front Raises
  'wger:66ed6788-a1d8-49a2-af4d-397107fbf5fb': ('glute-kickback-machine', [100, 60]), // Glute Kickback (Machine)
  'wger:f462df26-3264-48c2-b5aa-2374d0670c24': ('machine-hack-squat', [100, 75, 35]), // Hack Squats
  'wger:c0d9fe98-f4fe-49f3-8037-05e1984e7d2d': ('dumbbell-hammer-curl', [90, 80]), // Hammer Curls
  'wger:04365177-e078-489b-983a-8ac61b7346f1': ('cable-rope-hammer-curl', [90, 80]), // Hammercurls on Cable
  'wger:275fb49f-975c-4d6e-9d63-2c86ed740f40': ('barbell-incline-bench-press', [90, 80, 60]), // Incline Bench Press - Barbell
  'wger:70c99a4e-3340-4993-a7f1-2d2709dada1a': ('dumbbell-laying-reverse-fly', [100, 70, 40, 40]), // Incline Bench Reverse Fly
  'wger:55ff32e6-24ab-4303-9b50-176d60d48796': ('dumbbell-incline-chest-fly', [100, 50, 25]), // Incline Dumbbell Fly
  'wger:27eb3d4a-8677-4c1f-bf34-251e2b4741cb': ('dumbbell-incline-row-elbows-in', [100, 90, 50, 60]), // Incline Dumbbell Row
  'wger:85c28424-ab47-40d4-9a27-e1b9bfb01e7c': ('split-jerk', [100, 70, 80, 70, 60, 40, 40]), // Jerk OL
  'wger:67c2fe41-f1e9-4f75-b2cb-72d1f2e092f7': ('jm-press', [100, 50, 40]), // JM Press
  'wger:5cbaa028-114d-4a15-9a95-70d9b3146f30': ('kettlebell-sumo-deadlift', [100, 90, 80, 60, 50]), // kettlebell sumo deadlift
  'wger:91c47c8b-6290-4885-8921-df9aa7958c00': ('landmine-press', [100, 70, 70, 40]), // Landmine press
  'wger:28d18142-8777-4dba-a3a1-6151cec94500': ('leaning-cable-lateral-raise', [100, 40, 40]), // Lean-Away Cable Lateral Raise
  'wger:3bc8b411-a28d-4e1c-a6d1-769e18fe9881': ('lying-leg-curl', [100, 35, 30]), // Leg Curls (laying)
  'wger:440a5184-de58-4a86-a7ba-76ddeafaa855': ('seated-leg-curl', [100, 30]), // Leg Curls (sitting)
  'wger:49189e88-40b6-4c0d-a784-0cc3abbb8e75': ('hamstring-curl', [100, 35]), // Leg Curls (standing)
  'wger:62170477-90ec-463c-907e-9e523abc0a15': ('machine-leg-extension', [100]), // Leg Extension
  'wger:fd595232-b9ad-4216-bba1-92298f993ea9': ('hammer-strength-iso-lateral-row', [100, 90, 60, 60, 50, 40]), // Leverage Machine Iso Row
  'wger:183e7279-f052-4c70-8381-bbbda3bb9afe': ('barbell-box-squats', [100, 95, 50, 50, 45]), // Low Box Squat - Wide Stance
  'wger:8a356e9a-0058-4f60-b8d7-89147c3c371f': ('barbell-skullcrusher', [100]), // Lying Triceps Extensions
  'wger:1e827ef8-0a01-4b26-9e26-eff9d200acca': ('machine-pec-fly', [100, 50]), // Machine chest fly
  'wger:fc9d4980-c6a1-4786-b982-7ff56ca773f9': ('machine-chest-press', [100, 60, 60]), // Machine Chest Press
  'wger:b1eed626-112f-401c-a61d-bfe168fdedc7': ('machine-dips', [100, 70, 50]), // Machine Dip or Triceps Extension
  'wger:b5726562-82ed-451a-89d8-8c8b13c5019a': ('machine-hip-abduction', [100, 80]), // Machine Hip Abduction
  'wger:fe0c2a17-fad9-4235-8786-84bb1de93530': ('incline-machine-chest-press', [90, 80, 60]), // Machine Incline Chest Press
  'wger:e6bf0364-ccce-4053-afe1-eef206a50291': ('machine-pulldown', [100, 70, 60, 40, 40, 30]), // Machine Lat Pulldown
  'wger:3d2adf99-8fe9-45cb-b669-c5b18242e282': ('machine-lateral-raise', [100, 30, 40]), // Machine Lateral Raise
  'wger:8aae635b-cb15-4129-bc09-6951fa376274': ('machine-seated-calf-raise', [100]), // Machine Seated Calf Raise
  'wger:28b65190-cae2-4d15-8f4e-dde0d9cc4d4b': ('meadows-row', [100, 80, 80, 60, 50]), // Meadows Row
  'wger:3cad7b92-a16b-45dc-a53e-d6a01a158f8e': ('neutral-grip-lat-pulldown', [100, 70, 80, 40]), // Neutral Grip Lat Pulldown
  'wger:5ed12527-c8be-4e86-8f2a-cf9dd4781f5b': ('single-arm-overhead-cable-extension', [100]), // One Arm Overhead Cable Tricep Extension
  'wger:f2e17c8d-7285-4fd5-bfe8-26f407802850': ('cable-rope-overhead-tricep-extension', [100]), // Overhead Cable Tricep Extension
  'wger:e56f2970-e4c9-45eb-8e8c-52abb590e7a6': ('cable-pallof-press', [100, 90, 30]), // Pallof Press
  'wger:a4c97a23-f044-4095-a041-94d92ffe44bd': ('pause-squat', [100, 90, 50, 40, 35]), // Paused Squats
  'wger:748e9635-7958-4a41-b1ed-93de74c7ef72': ('pendlay-row', [100, 90, 60, 60, 50, 40]), // Pendelay Rows
  'wger:5d5122e0-65f3-4afc-ac36-21955e2c7dde': ('lever-lateral-wide-pulldown', [100, 90, 50, 50]), // Plate-Loaded Lat Pulldown
  'wger:52dec48d-25a4-4a78-b66b-ad6a773e143a': ('power-clean-no-overhead-press', [100, 90, 70, 80, 50, 50, 40, 60]), // Power Clean
  'wger:7eb52939-0e33-4319-829d-d8e142fc74d9': ('machine-preacher-curl', [100, 50]), // Preacher Curl Machine
  'wger:dd52fb99-9426-4a78-b446-20a8e3e4ec47': ('ez-bar-preacher-curl', [100, 50]), // Preacher Curls
  'wger:7f834f07-fa7b-46b6-8ffa-45930b0602db': ('machine-assisted-pull-up', [100, 80, 70, 40, 50, 30]), // Pull Ups on Machine
  'wger:9ccd53e0-8392-4e61-91aa-e4e5f4ea339c': ('dumbbell-pullover', [100, 80, 40]), // Pullover
  'wger:ad20ef5e-e360-4859-9110-668ee0c24721': ('machine-lat-pullover', [100, 40, 30, 40]), // Pullover Machine
  'wger:2cd5e3c6-a8c0-456a-ab47-5e7b3a435407': ('reverse-grip-barbell-curl', [100, 70]), // Reverse Curl
  'wger:1b95d961-1d5c-4ded-b25e-c090295ffe37': ('reverse-grip-barbell-bench-press', [90, 70, 70]), // Reverse Grip Bench Press
  'wger:edc44b1a-35d7-4c37-ab20-05842fb40576': ('ez-bar-reverse-preacher-curl', [100, 70]), // Reverse Preacher Curl (Close Grip)
  'wger:849f2fa6-42f9-4c59-90f6-275c8ada6725': ('selectorized-torso-rotation-machine', [100, 70]), // Rotary Torso Machine
  'wger:0ecfec6f-5d0f-4e8a-8d37-f6203a8923b8': ('machine-seated-cable-row', [100, 90, 60, 60, 50, 40]), // Seated Cable Row
  'wger:6995c30a-037f-4de3-ac4a-45384a1f38f9': ('seated-calf-raise', [100]), // Seated Dumbbell Calf Raise
  'wger:19fba43a-8363-4da3-82c6-d8a14628b5e7': ('seated-dumbbell-curl', [100, 50]), // Seated Dumbbell Curls
  'wger:9bcc7b4f-4172-4db7-be95-d7b659c486f5': ('machine-neutral-row', [100, 90, 60, 60, 50, 40]), // Seated Row (Machine)
  'wger:cc5bf1a3-29b5-4c5a-8600-5e35c79ab4bf': ('dumbbell-seated-overhead-tricep-extension', [100]), // Seated Triceps Press
  'wger:87affa4b-395b-437c-9581-2bd20ea5aa7c': ('dumbbell-seated-overhead-press', [100, 70, 70, 30]), // Shoulder Press, Dumbbells
  'wger:5912d7ed-6a0e-4b4c-b30a-fc9f3f890fc1': ('selectorized-overhead-press-machine', [100, 70, 70, 30]), // Shoulder Press, on Machine
  'wger:141bc870-56be-4749-a3b9-e56d5d5618b4': ('smith-machine-seated-overhead-press', [100, 70, 70, 30]), // Shoulder Press, on Multi Press
  'wger:6199b3c7-3ccb-47fa-89bb-ef7fef12c0e3': ('smith-machine-standing-shrugs', [100, 40, 30]), // Shrugs on Multipress
  'wger:270e108d-3cd2-45a9-807b-c357317eb15c': ('barbell-shrug', [100, 40, 30]), // Shrugs, Barbells
  'wger:72a945ec-3a7f-424b-9a05-1616ef7dce91': ('dumbbell-shrug', [100, 40, 30]), // Shrugs, Dumbbells
  'wger:9dfce8f0-39fc-4204-9f84-500ec42074e9': ('single-arm-dumbbell-overhead-press', [100, 70, 70, 30, 30]), // Single-arm dumbbell shoulder press
  'wger:b86fd8df-e726-4998-a7ee-000de0f70bf0': ('single-arm-lat-pulldown', [100, 70, 60, 30]), // Single-Arm Lat Pulldown
  'wger:a630de17-9170-434c-b486-96a6b8705506': ('single-leg-dumbbell-romanian-deadlift', [100, 90, 65, 40, 35, 30, 40]), // Single-Leg Deadlift with Dumbbell
  'wger:893c07ea-2e24-49b6-92e4-d0033eedec62': ('dumbbell-skullcrusher', [100]), // Skullcrusher Dumbbells
  'wger:95a7e546-e8f8-4521-a76b-983d94161b25': ('ez-bar-skullcrusher', [100]), // Skullcrusher SZ-bar
  'wger:092d0fbb-0409-470e-a087-beb9a378f3f7': ('smith-machine-close-grip-bench-press', [100, 70, 50]), // Smith Machine Close-grip Bench Press
  'wger:ef2df6a2-41df-4a25-b2e0-4808dc2c3305': ('smith-machine-incline-bench-press', [90, 80, 60]), // Smith Machine Slight Incline Press
  'wger:f3ef220b-a070-449c-a463-876d30cd9b14': ('smith-machine-squat', [100, 85, 40, 30]), // Smith machine squat
  'wger:22c59ede-970b-43e1-bb51-ac1c2be0b0e0': ('barbell-stiff-leg-deadlifts', [100, 90, 65, 40, 35, 30]), // Stiff-legged Deadlifts
  'wger:0f5fc602-afb6-4500-87da-f115f3ef3f47': ('straight-arm-lat-pulldown', [100, 40, 30, 30, 30]), // Straight-arm Pull Down (bar Attachment)
  'wger:2f7149c3-77ce-4313-a59c-aef82b5a730a': ('cable-rope-pullover', [100, 40, 30, 30, 30]), // Straight-arm Pull Down (rope Attachment)
  'wger:1eeccede-29c5-4f38-9ba7-d77c7c47993d': ('landmine-t-bar-rows', [100, 90, 60, 60, 50, 40]), // T-Bar row
  'wger:5915fabe-c941-4dac-b196-bc4e8c7ce57b': ('dumbbell-tricep-kickback', [100, 30]), // Tricep Dumbbell Kickback
  'wger:fc608f0e-d754-4911-ae59-8856952e7064': ('cable-rope-pushdown', [100, 25]), // Tricep Rope Pushdowns
  'wger:6c671e43-497f-4863-8d78-b592f3b5e7c6': ('machine-tricep-extension', [100]), // Triceps on Machine
  'wger:19133a0d-e6b2-4d57-8a84-8aac3d962a99': ('dumbbell-seated-overhead-tricep-extension', [100]), // Triceps Overhead (Dumbbell)
  'wger:309bfd2b-1af4-49db-b64b-d7d7c7dd39bb': ('dumbbell-turkish-get-up', [100, 90, 80, 70, 70, 70, 40]), // Turkish Get-Up
  'wger:5d40c67d-be59-4092-9c9c-301ca5310e2b': ('ez-bar-upright-row', [100, 90, 50, 30]), // Upright Row, SZ-bar
  'wger:55b9d286-c4cc-4a29-97ad-58cb13c2bb7e': ('wide-grip-lat-pulldown', [100, 90, 50, 50, 30]), // Wide-grip Pulldown
  'wger:f6471f4a-0290-4a71-9580-bf3d046fdb9d': ('cable-wrist-curl', [100]), // Wrist curl, cable
  'wger:2cc92db8-b245-44b8-b1d6-bf91c78c2ab9': ('dumbbell-wrist-curl', [100]), // Wrist curl, dumbbells
  'wger:9564ab2d-2534-4b47-bdf7-f2f653aae3de': ('zottman-curl', [100, 90]), // Zottman curl
};
