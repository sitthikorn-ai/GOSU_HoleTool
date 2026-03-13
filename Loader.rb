require 'sketchup.rb'

Sketchup.require File.join(File.dirname(__FILE__), 'HoleTool')

module Sunsettes::GOSU_HoleTool

  file = __FILE__
  unless file_loaded? file
    toolbarht = UI.toolbar('GOSU_HoleTool')
    if toolbarht.count() == 0
      toolbar = UI::Toolbar.new('GOSU_HoleTool')
      path_to_images = File.join(File.dirname(__FILE__), 'icons')

      command1 = UI::Command.new('GOSU_HoleTool') {
        model = Sketchup.active_model
        sel = model.selection
        if sel.empty?
          UI.messagebox("Please select Group/Component before activating Hole Tool.")
        else
          model.select_tool(HoleTool.new(sel.to_a))
        end
      }
      command1.small_icon = command1.large_icon = File.join(path_to_images, 'hole_tool.png')
      command1.tooltip = command1.menu_text = 'GOSU_HoleTool'
      command1.status_bar_text = 'Punch hole through selected solids (Rectangle or Face shape)'

      toolbar.add_item(command1)
      toolbar.show
    else
      toolbarht.show()
    end
  end

end
