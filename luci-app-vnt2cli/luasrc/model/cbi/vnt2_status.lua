local f = SimpleForm("vnt2", translate("Runtime Info"))
f.description = translate("View real-time status, control info, node list and route list")
f.reset = false
f.submit = false
f:append(Template("vnt2/vnt2_status"))

return f
