# encoding: utf-8

module Sunsettes::GOSU_HoleTool

  class HoleTool

    # Class variable to remember last used depth across tool invocations
    @@last_depth = nil

    # Colors (Blue theme)
    COLOR_PREVIEW  = Sketchup::Color.new(0, 120, 255, 80)    # Blue semi-transparent
    COLOR_RECT     = Sketchup::Color.new(0, 120, 255, 255)   # Blue solid
    COLOR_VALID    = Sketchup::Color.new(0, 200, 0, 255)     # Green for solid
    COLOR_INVALID  = Sketchup::Color.new(255, 0, 0, 255)     # Red for non-solid
    COLOR_DIM_TEXT = Sketchup::Color.new(0, 80, 200, 255)    # Blue for dimension text

    LINE_WIDTH_PREVIEW = 2
    LINE_WIDTH_RECT    = 3

    def initialize(selected_entities)
      @model = Sketchup.active_model

      # Separate faces (loose entities) from groups/components
      @cutting_faces = selected_entities.select { |e| e.is_a?(Sketchup::Face) }
      @selected = selected_entities.select { |e|
        e.is_a?(Sketchup::Group) || e.is_a?(Sketchup::ComponentInstance)
      }

      if @selected.empty?
        UI.messagebox("No Group or ComponentInstance selected.\nPlease select solid groups/components first.")
        return
      end

      # Categorize solid vs non-solid
      # For non-solid Group/Component, recursively search for solid children
      # Each entry: {entity:, parent_ents:, world_transform:}
      @solid_infos = []
      @non_solids = []
      @selected.each do |ent|
        if entity_is_solid?(ent)
          @solid_infos << {
            entity: ent,
            parent_ents: @model.active_entities,
            world_transform: Geom::Transformation.new
          }
        else
          # Try to find solid children recursively
          child_infos = collect_solids_recursive(ent, ent.transformation)
          if child_infos.empty?
            @non_solids << ent
          else
            @solid_infos.concat(child_infos)
          end
        end
      end
      @solids = @solid_infos.map { |info| info[:entity] }

      @ip1 = Sketchup::InputPoint.new
      @ip2 = Sketchup::InputPoint.new
      @ip_mouse = Sketchup::InputPoint.new

      @state = 0        # 0 = waiting for point1, 1 = waiting for point2
      @pt1 = nil
      @pt2 = nil

      # Depth control
      @custom_depth = @@last_depth  # Use last saved depth as default

      # VCB mode: false = Dimensions mode (default), true = Depth mode (Ctrl)
      @vcb_depth_mode = false

      # Face-based mode flag
      @face_mode = !@cutting_faces.empty?
    end

    # -------------------------------------------------------
    def activate
      # Warn about non-solid entities upfront
      if @non_solids.length > 0
        names = @non_solids.map { |e|
          n = e.is_a?(Sketchup::Group) ? e.name : e.definition.name
          n = "(unnamed)" if n.nil? || n.empty?
          n
        }.join(", ")
        UI.messagebox(
          "Warning: The following entities are NOT solid and have no solid children — will be skipped:\n#{names}\n\n" \
          "Solid count: #{@solids.length}\nNon-solid (skipped): #{@non_solids.length}"
        )
      end

      if @solids.empty?
        UI.messagebox("No solid entities found in selection. Tool cancelled.")
        Sketchup.send_action("selectSelectionTool:")
        return
      end

      # Check SketchUp Pro for Solid Tools
      unless Sketchup.is_pro?
        UI.messagebox("Hole Tool requires SketchUp Pro for Solid Tools (subtract).\nTool cancelled.")
        Sketchup.send_action("selectSelectionTool:")
        return
      end

      # Face-based mode: immediately perform cutting and exit
      if @face_mode
        perform_face_hole_operation
        Sketchup.send_action("selectSelectionTool:")
        return
      end

      @state = 0
      update_status_text
      update_vcb_label
    end

    # -------------------------------------------------------
    def deactivate(view)
      view.invalidate
    end

    # -------------------------------------------------------
    def resume(view)
      update_status_text
      view.invalidate
    end

    # -------------------------------------------------------
    def onCancel(reason, view)
      reset_tool
      view.invalidate
    end

    # -------------------------------------------------------
    def onKeyDown(key, repeat, flags, view)
      if key == 27  # Escape key
        if @state == 1
          # Cancel back to state 0
          @state = 0
          @pt1 = nil
          @vcb_depth_mode = false
          update_status_text
          update_vcb_label
          view.invalidate
        else
          # Exit tool
          Sketchup.send_action("selectSelectionTool:")
        end
      elsif key == COPY_MODIFIER_KEY  # Ctrl key
        @vcb_depth_mode = !@vcb_depth_mode
        update_status_text
        update_vcb_label
        view.invalidate
      end
    end

    # -------------------------------------------------------
    # Enable VCB (Value Control Box) for depth input
    def enableVCB?
      return true
    end

    # -------------------------------------------------------
    # Handle user text input from VCB (works like native SU tools)
    def onUserText(text, view)
      if @vcb_depth_mode
        # Depth mode: parse single depth value
        begin
          depth = text.to_l
          if depth > 0
            @custom_depth = depth
            @@last_depth = depth  # Save as default for next use
            update_status_text
            update_vcb_label
            view.invalidate
          else
            UI.beep
          end
        rescue ArgumentError
          UI.beep
        end
      else
        # Dimensions mode: parse "width;height" or "width,height"
        # Only applicable when state == 1 (first point already picked)
        if @state == 1 && @pt1
          begin
            parts = text.split(/[;,x]/).map(&:strip)
            if parts.length == 2
              w = parts[0].to_l
              h = parts[1].to_l
              if w != 0 && h != 0
                # Determine the cutting plane based on camera direction
                camera = @model.active_view.camera
                cam_dir = camera.direction
                ax = cam_dir.x.abs
                ay = cam_dir.y.abs
                az = cam_dir.z.abs

                # Determine sign from current mouse position relative to pt1
                mouse_pt = @ip_mouse.valid? ? @ip_mouse.position : @pt1

                if ax >= ay && ax >= az
                  # Camera along X -> YZ plane
                  sign_w = (mouse_pt.y >= @pt1.y) ? 1 : -1
                  sign_h = (mouse_pt.z >= @pt1.z) ? 1 : -1
                  @pt2 = Geom::Point3d.new(@pt1.x, @pt1.y + sign_w * w, @pt1.z + sign_h * h)
                elsif ay >= ax && ay >= az
                  # Camera along Y -> XZ plane
                  sign_w = (mouse_pt.x >= @pt1.x) ? 1 : -1
                  sign_h = (mouse_pt.z >= @pt1.z) ? 1 : -1
                  @pt2 = Geom::Point3d.new(@pt1.x + sign_w * w, @pt1.y, @pt1.z + sign_h * h)
                else
                  # Camera along Z -> XY plane
                  sign_w = (mouse_pt.x >= @pt1.x) ? 1 : -1
                  sign_h = (mouse_pt.y >= @pt1.y) ? 1 : -1
                  @pt2 = Geom::Point3d.new(@pt1.x + sign_w * w, @pt1.y + sign_h * h, @pt1.z)
                end

                view.invalidate

                # Execute the hole operation
                perform_hole_operation
                reset_tool
                view.invalidate
              else
                UI.beep
              end
            else
              UI.beep
            end
          rescue ArgumentError
            UI.beep
          end
        else
          UI.beep
        end
      end
    end

    # -------------------------------------------------------
    def onMouseMove(flags, x, y, view)
      @ip_mouse.pick(view, x, y)

      if @state == 0
        @ip1.pick(view, x, y)
      elsif @state == 1
        @ip2.pick(view, x, y)
        # Update VCB with current dimensions (when not in depth mode)
        update_vcb_label unless @vcb_depth_mode
      end

      view.tooltip = @ip_mouse.tooltip
      view.invalidate
    end

    # -------------------------------------------------------
    def onLButtonDown(flags, x, y, view)
      @ip_mouse.pick(view, x, y)

      if @state == 0
        # Set first corner
        @pt1 = @ip_mouse.position.clone
        @ip1.copy!(@ip_mouse)
        @state = 1
        @vcb_depth_mode = false  # Start in Dimensions mode
        update_status_text
        update_vcb_label
        view.invalidate

      elsif @state == 1
        # Set second corner and execute
        @pt2 = @ip_mouse.position.clone
        @ip2.copy!(@ip_mouse)
        view.invalidate

        # Execute the hole operation
        perform_hole_operation
        
        # Reset for next hole
        reset_tool
        view.invalidate
      end
    end

    # -------------------------------------------------------
    def draw(view)
      if @state == 0 && @ip1.valid?
        @ip1.draw(view)
      end

      if @state == 1
        # Draw first point marker
        @ip1.draw(view) if @ip1.valid? && @ip1.display?

        # Draw current mouse point
        if @ip_mouse.valid?
          @ip_mouse.draw(view) if @ip_mouse.display?

          # Draw preview rectangle
          if @pt1
            pt_mouse = @ip_mouse.position
            draw_preview_rectangle(view, @pt1, pt_mouse)

            # Draw dimensions text near cursor (like native Rectangle Tool)
            dims = compute_dimensions(@pt1, pt_mouse)
            if dims
              dim_text = "#{Sketchup.format_length(dims[0].abs)} x #{Sketchup.format_length(dims[1].abs)}"
              screen_pt = view.screen_coords(pt_mouse)
              text_pos = [screen_pt.x + 20, screen_pt.y - 10, 0]
              view.draw_text(text_pos, dim_text, :size => 12, :bold => true, :color => COLOR_DIM_TEXT)
            end
          end
        end

        # Draw depth info text on screen
        if @custom_depth
          depth_text = "Depth: #{@custom_depth.to_s}"
          view.draw_text([15, 50, 0], depth_text, :size => 14, :bold => true, :color => COLOR_RECT)
        end

        # Draw Ctrl mode indicator
        if @vcb_depth_mode
          view.draw_text([15, 75, 0], "[Ctrl] Depth Mode", :size => 12, :bold => true, :color => COLOR_RECT)
        end

      end
    end

    # -------------------------------------------------------
    def getExtents
      bb = Geom::BoundingBox.new
      bb.add(@pt1) if @pt1
      bb.add(@ip_mouse.position) if @ip_mouse.valid?
      bb
    end

    private

    # -------------------------------------------------------
    def update_status_text
      case @state
      when 0
        Sketchup.status_text = "GOSU HoleTool: Click first corner of the hole rectangle. (#{@solids.length} solids selected)"
      when 1
        depth_info = @custom_depth ? " [Depth: #{@custom_depth.to_s}]" : " [Depth: Auto]"
        mode_info = @vcb_depth_mode ? " | VCB: Depth mode" : " | VCB: Dimensions mode"
        Sketchup.status_text = "GOSU HoleTool: Click second corner or type dimensions. Ctrl=toggle Depth. ESC=cancel.#{depth_info}#{mode_info}"
      end
    end

    # -------------------------------------------------------
    def update_vcb_label
      if @vcb_depth_mode
        Sketchup.vcb_label = "Depth:"
        Sketchup.vcb_value = @custom_depth ? Sketchup.format_length(@custom_depth.abs) : ""
      else
        Sketchup.vcb_label = "Dimensions:"
        if @state == 1 && @pt1 && @ip_mouse.valid?
          dims = compute_dimensions(@pt1, @ip_mouse.position)
          if dims
            w_str = Sketchup.format_length(dims[0].abs)
            h_str = Sketchup.format_length(dims[1].abs)
            Sketchup.vcb_value = "#{w_str};#{h_str}"
          else
            Sketchup.vcb_value = ""
          end
        else
          Sketchup.vcb_value = ""
        end
      end
    end

    # -------------------------------------------------------
    def reset_tool
      @state = 0
      @pt1 = nil
      @pt2 = nil
      @ip1 = Sketchup::InputPoint.new
      @ip2 = Sketchup::InputPoint.new
      @ip_mouse = Sketchup::InputPoint.new
      @vcb_depth_mode = false
      update_status_text
      update_vcb_label
    end

    # -------------------------------------------------------
    # Compute the width and height dimensions of the rectangle
    # based on the current camera viewing direction
    def compute_dimensions(p1, p2)
      camera = @model.active_view.camera
      cam_dir = camera.direction
      ax = cam_dir.x.abs
      ay = cam_dir.y.abs
      az = cam_dir.z.abs

      if ax >= ay && ax >= az
        # Camera along X -> YZ plane
        w = (p2.y - p1.y).abs.to_l
        h = (p2.z - p1.z).abs.to_l
      elsif ay >= ax && ay >= az
        # Camera along Y -> XZ plane
        w = (p2.x - p1.x).abs.to_l
        h = (p2.z - p1.z).abs.to_l
      else
        # Camera along Z -> XY plane
        w = (p2.x - p1.x).abs.to_l
        h = (p2.y - p1.y).abs.to_l
      end

      return [w, h]
    end

    # -------------------------------------------------------
    def entity_is_solid?(ent)
      if ent.respond_to?(:manifold?)
        return ent.manifold?
      end
      # Fallback: check via volume
      if ent.respond_to?(:volume)
        return ent.volume > 0
      end
      false
    end

    # -------------------------------------------------------
    def draw_preview_rectangle(view, p1, p2)
      # Compute rectangle corners based on the two clicked points
      # The rectangle is drawn on the plane that contains both points
      # We create a rectangle that spans the full height of all selected solids

      # Get bounding box of all solids in world space
      combined_bb = compute_world_bounding_box

      # Determine the rectangle corners in 3D
      corners = compute_rect_corners(p1, p2, combined_bb)

      return if corners.nil? || corners.length < 4

      # Draw filled preview
      view.drawing_color = COLOR_PREVIEW
      view.draw(GL_QUADS, corners[0..3])

      # Draw outline
      view.line_width = LINE_WIDTH_RECT
      view.drawing_color = COLOR_RECT
      lines = [
        corners[0], corners[1],
        corners[1], corners[2],
        corners[2], corners[3],
        corners[3], corners[0]
      ]
      view.draw(GL_LINES, lines)

      # If there's a back face (full cutting box preview), draw it too
      if corners.length >= 8
        view.drawing_color = COLOR_PREVIEW
        view.draw(GL_QUADS, corners[4..7])

        view.line_width = LINE_WIDTH_PREVIEW
        view.drawing_color = COLOR_RECT
        back_lines = [
          corners[4], corners[5],
          corners[5], corners[6],
          corners[6], corners[7],
          corners[7], corners[4]
        ]
        view.draw(GL_LINES, back_lines)

        # Connect front to back
        connect_lines = [
          corners[0], corners[4],
          corners[1], corners[5],
          corners[2], corners[6],
          corners[3], corners[7]
        ]
        view.line_stipple = "_"
        view.draw(GL_LINES, connect_lines)
        view.line_stipple = ""
      end
    end

    # -------------------------------------------------------
    # Compute rectangle corners for the cutting box.
    # p1, p2 define opposite corners of the rectangle on the "front" face.
    # The cutting box extends through all selected solids.
    def compute_rect_corners(p1, p2, combined_bb)
      # Determine the dominant plane based on the two points
      dx = (p2.x - p1.x).abs
      dy = (p2.y - p1.y).abs
      dz = (p2.z - p1.z).abs

      # We need to figure out which face/plane the user is clicking on.
      # Strategy: use the camera direction to determine the cutting direction (normal).
      camera = @model.active_view.camera
      cam_dir = camera.direction  # direction camera is looking

      # Determine which axis is most aligned with camera direction
      ax = cam_dir.x.abs
      ay = cam_dir.y.abs
      az = cam_dir.z.abs

      # Extend beyond the combined bounding box (default)
      margin = 1.0.m  # 1 meter margin

      if ax >= ay && ax >= az
        # Camera looking along X axis -> cutting plane is YZ
        y_min = [p1.y, p2.y].min
        y_max = [p1.y, p2.y].max
        z_min = [p1.z, p2.z].min
        z_max = [p1.z, p2.z].max

        if @custom_depth
          half_depth = @custom_depth / 2.0
          x_front = p1.x - half_depth
          x_back  = p1.x + half_depth
        else
          x_front = combined_bb.min.x - margin
          x_back  = combined_bb.max.x + margin
        end

        front = [
          Geom::Point3d.new(x_front, y_min, z_min),
          Geom::Point3d.new(x_front, y_max, z_min),
          Geom::Point3d.new(x_front, y_max, z_max),
          Geom::Point3d.new(x_front, y_min, z_max)
        ]
        back = [
          Geom::Point3d.new(x_back, y_min, z_min),
          Geom::Point3d.new(x_back, y_max, z_min),
          Geom::Point3d.new(x_back, y_max, z_max),
          Geom::Point3d.new(x_back, y_min, z_max)
        ]
        return front + back

      elsif ay >= ax && ay >= az
        # Camera looking along Y axis -> cutting plane is XZ
        x_min = [p1.x, p2.x].min
        x_max = [p1.x, p2.x].max
        z_min = [p1.z, p2.z].min
        z_max = [p1.z, p2.z].max

        if @custom_depth
          half_depth = @custom_depth / 2.0
          y_front = p1.y - half_depth
          y_back  = p1.y + half_depth
        else
          y_front = combined_bb.min.y - margin
          y_back  = combined_bb.max.y + margin
        end

        front = [
          Geom::Point3d.new(x_min, y_front, z_min),
          Geom::Point3d.new(x_max, y_front, z_min),
          Geom::Point3d.new(x_max, y_front, z_max),
          Geom::Point3d.new(x_min, y_front, z_max)
        ]
        back = [
          Geom::Point3d.new(x_min, y_back, z_min),
          Geom::Point3d.new(x_max, y_back, z_min),
          Geom::Point3d.new(x_max, y_back, z_max),
          Geom::Point3d.new(x_min, y_back, z_max)
        ]
        return front + back

      else
        # Camera looking along Z axis -> cutting plane is XY
        x_min = [p1.x, p2.x].min
        x_max = [p1.x, p2.x].max
        y_min = [p1.y, p2.y].min
        y_max = [p1.y, p2.y].max

        if @custom_depth
          half_depth = @custom_depth / 2.0
          z_front = p1.z - half_depth
          z_back  = p1.z + half_depth
        else
          z_front = combined_bb.min.z - margin
          z_back  = combined_bb.max.z + margin
        end

        front = [
          Geom::Point3d.new(x_min, y_min, z_front),
          Geom::Point3d.new(x_max, y_min, z_front),
          Geom::Point3d.new(x_max, y_max, z_front),
          Geom::Point3d.new(x_min, y_max, z_front)
        ]
        back = [
          Geom::Point3d.new(x_min, y_min, z_back),
          Geom::Point3d.new(x_max, y_min, z_back),
          Geom::Point3d.new(x_max, y_max, z_back),
          Geom::Point3d.new(x_min, y_max, z_back)
        ]
        return front + back
      end
    end

    # -------------------------------------------------------
    def perform_hole_operation
      return if @pt1.nil? || @pt2.nil?
      return if @solid_infos.empty?

      combined_bb = compute_world_bounding_box

      @model.start_operation("Hole Tool", false)

      success_count = 0
      fail_count = 0
      skipped_names = []
      total = @solid_infos.length

      @solid_infos.each do |info|
        solid_ent = info[:entity]
        parent_ents = info[:parent_ents]
        world_transform = info[:world_transform]

        unless solid_ent.valid?
          fail_count += 1
          next
        end

        # Create cutting solid in the SAME context as the target solid
        cutting_group = create_cutting_solid(combined_bb, parent_ents, world_transform)

        unless cutting_group
          fail_count += 1
          next
        end

        begin
          result = cutting_group.subtract(solid_ent)
          if result
            success_count += 1
          else
            fail_count += 1
            ent_name = get_entity_name(solid_ent)
            skipped_names << ent_name
            cutting_group.erase! if cutting_group.valid?
          end
        rescue => e
          fail_count += 1
          ent_name = get_entity_name(solid_ent)
          skipped_names << "#{ent_name} (#{e.message})"
          cutting_group.erase! if cutting_group.valid?
        end
      end

      @model.commit_operation

      # Report results via status bar
      msg = "Hole Tool Complete! Punched: #{success_count}/#{total}"
      if fail_count > 0
        msg += " | Failed: #{fail_count}"
        msg += " (#{skipped_names.join(', ')})" unless skipped_names.empty?
      end
      Sketchup.status_text = msg

      # Clear selection
      @model.selection.clear

      # Return to the Select Tool
      Sketchup.send_action("selectSelectionTool:")
    end

    # -------------------------------------------------------
    # Create cutting solid in the specified entities context,
    # transforming world-space coordinates to local space.
    def create_cutting_solid(combined_bb, parent_ents, world_transform)
      corners = compute_rect_corners(@pt1, @pt2, combined_bb)
      return nil if corners.nil? || corners.length < 8

      # Transform corners from world space to local space
      inv_transform = world_transform.inverse
      local_corners = corners.map { |pt| pt.transform(inv_transform) }

      # Build a box from 8 corner points in the target context
      p0, p1, p2, p3 = local_corners[0], local_corners[1], local_corners[2], local_corners[3]
      p4, p5, p6, p7 = local_corners[4], local_corners[5], local_corners[6], local_corners[7]

      group = parent_ents.add_group
      g_ents = group.entities

      # Front face
      g_ents.add_face(p0, p1, p2, p3)
      # Back face
      g_ents.add_face(p4, p5, p6, p7)
      # Bottom face
      g_ents.add_face(p0, p1, p5, p4)
      # Top face
      g_ents.add_face(p3, p2, p6, p7)
      # Left face
      g_ents.add_face(p0, p3, p7, p4)
      # Right face
      g_ents.add_face(p1, p2, p6, p5)

      # Verify it's solid
      unless entity_is_solid?(group)
        # Proceed anyway - subtract may still work
      end

      group
    end

    # -------------------------------------------------------
    def get_entity_name(ent)
      if ent.is_a?(Sketchup::Group)
        name = ent.name
        name = "(unnamed group)" if name.nil? || name.empty?
      elsif ent.is_a?(Sketchup::ComponentInstance)
        name = ent.definition.name
        name = "(unnamed component)" if name.nil? || name.empty?
      else
        name = "(unknown)"
      end
      name
    end

    # -------------------------------------------------------
    # Recursively collect all solid Group/ComponentInstance children
    # from a non-solid parent entity, at all nesting levels.
    # Returns array of {entity:, parent_ents:, world_transform:}
    def collect_solids_recursive(ent, parent_transform = Geom::Transformation.new)
      results = []
      children = nil

      if ent.is_a?(Sketchup::Group)
        children = ent.entities
        world_transform = parent_transform
      elsif ent.is_a?(Sketchup::ComponentInstance)
        children = ent.definition.entities
        world_transform = parent_transform
      end

      return results unless children

      children.each do |child|
        next unless child.is_a?(Sketchup::Group) || child.is_a?(Sketchup::ComponentInstance)
        child_world = world_transform * child.transformation
        if entity_is_solid?(child)
          results << {
            entity: child,
            parent_ents: children,
            world_transform: world_transform
          }
        else
          # Recurse deeper
          results.concat(collect_solids_recursive(child, child_world))
        end
      end

      results
    end

    # -------------------------------------------------------
    # Compute world-space bounding box for all solid entities
    def compute_world_bounding_box
      combined_bb = Geom::BoundingBox.new
      @solid_infos.each do |info|
        ent = info[:entity]
        next unless ent.valid?
        wt = info[:world_transform] * ent.transformation
        bb = ent.bounds
        8.times { |i| combined_bb.add(bb.corner(i).transform(wt)) }
      end
      combined_bb
    end

    # -------------------------------------------------------
    # Face-based hole cutting: extrude selected faces into solids
    # and subtract from all solids.
    def perform_face_hole_operation
      return if @cutting_faces.empty? || @solid_infos.empty?

      # Calculate combined bounding box in world space for auto depth
      combined_bb = compute_world_bounding_box

      @model.start_operation("Hole Tool (Face)", false)

      success_count = 0
      fail_count = 0
      skipped_names = []
      total = @solid_infos.length

      @solid_infos.each do |info|
        solid_ent = info[:entity]
        parent_ents = info[:parent_ents]
        world_transform = info[:world_transform]

        unless solid_ent.valid?
          fail_count += 1
          next
        end

        # Create a cutting solid from the faces in the same context
        cutting_group = create_cutting_solid_from_faces(combined_bb, parent_ents, world_transform)

        unless cutting_group
          fail_count += 1
          next
        end

        begin
          result = cutting_group.subtract(solid_ent)
          if result
            success_count += 1
          else
            fail_count += 1
            ent_name = get_entity_name(solid_ent)
            skipped_names << ent_name
            cutting_group.erase! if cutting_group.valid?
          end
        rescue => e
          fail_count += 1
          ent_name = get_entity_name(solid_ent)
          skipped_names << "#{ent_name} (#{e.message})"
          cutting_group.erase! if cutting_group.valid?
        end
      end

      # Clean up original loose faces and their edges
      edges_to_erase = []
      @cutting_faces.each do |f|
        next unless f.valid?
        f.edges.each { |e| edges_to_erase << e }
      end
      @cutting_faces.each { |f| f.erase! if f.valid? }
      edges_to_erase.uniq!
      edges_to_erase.each { |e| e.erase! if e.valid? && e.faces.empty? }

      @model.commit_operation

      # Report results
      msg = "Hole Tool (Face) Complete! Punched: #{success_count}/#{total}"
      if fail_count > 0
        msg += " | Failed: #{fail_count}"
        msg += " (#{skipped_names.join(', ')})" unless skipped_names.empty?
      end
      Sketchup.status_text = msg

      # Clear selection
      @model.selection.clear

      # Return to the Select Tool
      Sketchup.send_action("selectSelectionTool:")
    end

    # -------------------------------------------------------
    # Create a cutting solid from faces in the specified context,
    # transforming world-space coordinates to local space.
    def create_cutting_solid_from_faces(combined_bb, parent_ents, world_transform)
      inv_transform = world_transform.inverse

      # Create a group in the target context
      group = parent_ents.add_group
      g_ents = group.entities

      # Copy each cutting face into the group (transformed to local space)
      face_refs = []
      @cutting_faces.each do |src_face|
        next unless src_face.valid?
        # Transform outer loop points to local space
        outer_pts = src_face.outer_loop.vertices.map { |v|
          v.position.transform(inv_transform)
        }
        new_face = g_ents.add_face(outer_pts)
        next unless new_face

        # Also copy inner loops (for faces with holes)
        src_face.loops.each do |loop|
          next if loop == src_face.outer_loop
          inner_pts = loop.vertices.map { |v|
            v.position.transform(inv_transform)
          }
          g_ents.add_face(inner_pts)
        end

        face_refs << new_face
      end

      if face_refs.empty?
        group.erase! if group.valid?
        return nil
      end

      # Determine extrusion depth and direction
      primary_face = face_refs.first
      normal = primary_face.normal

      if @custom_depth
        depth = @custom_depth
      else
        # Auto depth: generous depth to cut through everything
        bb_diag = combined_bb.diagonal
        depth = bb_diag + 2.0.m
      end

      # PushPull to extrude
      face_refs.each do |f|
        next unless f.valid?
        f.pushpull(-depth)
      end

      # No centering needed when using custom depth in face mode;
      # pushpull(-depth) already created the cut at the correct local start surface inward.

      # Verify it's solid
      unless entity_is_solid?(group)
        # Proceed anyway - subtract may still work
      end

      group
    end

  end # class HoleTool

end # module
