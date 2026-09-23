DROP MODELS HERE
================

Put any .gguf file in this folder and it appears in the picker when you run:

    .\04-run-cluster.ps1

To see what's available without starting anything:

    .\04-run-cluster.ps1 -List


WHERE TO GET .gguf FILES
------------------------
huggingface.co -- search for your model name plus "GGUF".
Repos by  bartowski,  unsloth,  ggml-org  are reliable.
Open the "Files" tab and download the single .gguf you want.


WHICH QUANT
-----------
Q4_K_M   default choice, good quality/size balance
Q5_K_M   better quality if you have room
Q6_K     near-lossless, much larger
Q3_K_M   only if desperate -- quality drops noticeably


SIZE LIMIT ON THIS CLUSTER
--------------------------
Pooled VRAM is about 8.7 GB (RTX 4050 ~5.0 + GTX 1650 ~3.8).

    under 7.5 GB   comfortable
    7.5 - 8.7 GB   tight, lower -CtxSize if it fails to load
    over 8.7 GB    spills into system RAM, very slow

Check the file size on the Hugging Face page before downloading.
The picker shows a "Fits" column based on this budget. Adjust it with
-VramBudgetGB if your free VRAM changes.


MULTI-PART MODELS
-----------------
Large models are sometimes split like:

    model-00001-of-00003.gguf
    model-00002-of-00003.gguf
    model-00003-of-00003.gguf

Put ALL parts in this folder. The picker lists only the first one and
llama.cpp loads the rest automatically. The size shown is the total.


NOTE
----
Files here are not tracked or synced anywhere. They can be large --
keep an eye on disk space.
