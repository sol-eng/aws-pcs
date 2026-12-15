-- Route jobs that request a non-zero number of GPUs to the "gpu" partition
-- (--gres=gpu[:type]:N, --gpus/-G, --gpus-per-node/-task/-socket, --tres-per-task)

local function requests_gpu(value, need_gpu_name)
  if value == nil or value == "" then return false end
  for item in string.gmatch(value, "[^,]+") do
    if not need_gpu_name or string.find(item, "gpu", 1, true) then
      local n = string.match(item, "[:=](%d+)$") or string.match(item, "^(%d+)$")
      if n == nil or tonumber(n) > 0 then return true end
    end
  end
  return false
end

function slurm_cli_setup_defaults(options, early_pass)
  return slurm.SUCCESS
end

function slurm_cli_pre_submit(options, pack_offset)
  -- Leave job steps (srun inside an allocation) alone
  if os.getenv("SLURM_JOB_ID") ~= nil then return slurm.SUCCESS end
  if requests_gpu(options["gres"], true)
    or requests_gpu(options["tres-per-task"], true)
    or requests_gpu(options["gpus"], false)
    or requests_gpu(options["gpus-per-node"], false)
    or requests_gpu(options["gpus-per-task"], false)
    or requests_gpu(options["gpus-per-socket"], false) then
    options["partition"] = "gpu"
  end
  return slurm.SUCCESS
end

function slurm_cli_post_submit(offset, job_id, step_id)
  return slurm.SUCCESS
end
