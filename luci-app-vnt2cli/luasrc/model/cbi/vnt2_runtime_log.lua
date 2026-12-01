local f = SimpleForm("vnt2", translate("Runtime Log"))
f.description = translate("View runtime, download and install logs in real time")
f.reset = false
f.submit = false
f:append(Template("vnt2/vnt2_runtime_log"))

return f
