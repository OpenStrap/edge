// Exercises the band can count reps for: the forearm swings about the elbow on
// every rep (curls and triceps extensions). Keys are catalogue exercise keys.
// Wrist curls, presses, rows and dips are deliberately absent.
const kRepCountExercises = <String>{
  'barbell_curl',
  'triceps_pushdown',
  'overhead_extension',
  'wger:eb9476ac-2c00-4f49-a40f-f81682161a75', // Alternating dumbbell hammer curl
  'wger:13234b53-ea0c-41f1-9069-776865ea8eff', // Barbell Triceps Extension
  'wger:06968051-a818-489c-9fbb-ddb94a001245', // Bayesian Curl
  'wger:563203ce-1867-4376-aa7f-a0356808c0ae', // Bent-Over Dumbbell Triceps Extension
  'wger:e68f6d51-fe02-4175-b277-dec0c1521f36', // Biceps Curl Machine
  'wger:42227131-9b1e-4220-b082-c523f0651057', // Biceps Curls With SZ-bar
  'wger:b1bf02cf-17b2-4bfc-a5b0-4ff7a2768dbb', // Cable Concentration Curl
  'wger:479ef6f0-5274-4da7-b5ad-67528ff3c8fd', // Cable Curls
  'wger:1ea73578-08a5-4f3e-9255-3c58b29b170d', // Cable Tricep Kickback
  'wger:46e0f60c-fdc0-489a-82e4-a5b7476a5c21', // Dumbbell Concentration Curl
  'wger:99846da5-5dc8-4de1-ba55-ae2b4c03c30d', // Dumbbell Curl
  'wger:43e85cb8-51d0-4892-b1bf-80a3cb111ff6', // Dumbbell Incline Curl
  'wger:d8bddb58-91b0-4d7b-8ec1-cd742584b607', // Dumbbell Triceps Extension
  'wger:2affa71f-7308-4448-af57-dc44b424090e', // Dumbell Tate Press
  'wger:6b68043c-a900-41f4-89fb-ea5c8193f216', // Floor Skull Crusher
  'wger:c0d9fe98-f4fe-49f3-8037-05e1984e7d2d', // Hammer Curls
  'wger:04365177-e078-489b-983a-8ac61b7346f1', // Hammercurls on Cable
  'wger:8a356e9a-0058-4f60-b8d7-89147c3c371f', // Lying Triceps Extensions
  'wger:5ed12527-c8be-4e86-8f2a-cf9dd4781f5b', // One Arm Overhead Cable Tricep Extension
  'wger:c7058ff8-ca3b-4822-abdb-6341ce37c4d1', // Overhand Cable Curl
  'wger:f2e17c8d-7285-4fd5-bfe8-26f407802850', // Overhead Cable Tricep Extension
  'wger:7eb52939-0e33-4319-829d-d8e142fc74d9', // Preacher Curl Machine
  'wger:dd52fb99-9426-4a78-b446-20a8e3e4ec47', // Preacher Curls
  'wger:2cd5e3c6-a8c0-456a-ab47-5e7b3a435407', // Reverse Curl
  'wger:edc44b1a-35d7-4c37-ab20-05842fb40576', // Reverse Preacher Curl (Close Grip)
  'wger:19fba43a-8363-4da3-82c6-d8a14628b5e7', // Seated Dumbbell Curls
  'wger:cc5bf1a3-29b5-4c5a-8600-5e35c79ab4bf', // Seated Triceps Press
  'wger:c85e6137-2577-4e28-82c2-427407d534eb', // Single-arm Preacher Curl
  'wger:893c07ea-2e24-49b6-92e4-d0033eedec62', // Skullcrusher Dumbbells
  'wger:95a7e546-e8f8-4521-a76b-983d94161b25', // Skullcrusher SZ-bar
  'wger:5915fabe-c941-4dac-b196-bc4e8c7ce57b', // Tricep Dumbbell Kickback
  'wger:fc608f0e-d754-4911-ae59-8856952e7064', // Tricep Rope Pushdowns
  'wger:6c671e43-497f-4863-8d78-b592f3b5e7c6', // Triceps on Machine
  'wger:19133a0d-e6b2-4d57-8a84-8aac3d962a99', // Triceps Overhead (Dumbbell)
  'wger:9564ab2d-2534-4b47-bdf7-f2f653aae3de', // Zottman curl
};
